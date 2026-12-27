//! GinaDB — B7 r1: `gina-query` CLI — fixed query bank over the C ABI.
//!
//! Usage: gina-query [db-dir]     (default: b7-demo-data, seeded deterministically)
//!
//! What it proves (session acceptance, TASK-PACKET-S3 §Criterios):
//!   1. EXPLAIN — deterministic, printed for every bank query;
//!   2. <= 2x   — chosen plan cost vs exhaustive enumeration, per query;
//!   3. differential — plan-executed rows == brute-force composition rows,
//!      Wyhash checksums over the canonical form;
//!   4. regressions elsewhere stay green (gina-ffi-demo, gina-inspect).
//!
//! The engine C++ stays untouched (oracle, P11): everything here goes
//! through the frozen C ABI of libginadb.so.

const std = @import("std");
const pl = @import("planner");
const gina = @import("gina.zig");

// gina_schema is in the C ABI but not yet wrapped by gina.zig; bind it here
// (gina.zig stays untouched this session — minimal-change rule).
extern fn gina_schema(db: ?*anyopaque, table: [*:0]const u8) callconv(.c) ?[*:0]u8;

const Ctx = struct {
    db: *gina.Database,
    a: std.mem.Allocator,
    knn_vec: []const f32,
    cat: pl.Catalog,
};

// ---------------------------------------------------------------------------
// Leaves: C ABI behind the planner's callback frontier
// ---------------------------------------------------------------------------

fn keyOf(a: std.mem.Allocator, fields: std.json.Value, pk: []const u8) []const u8 {
    if (fields != .object) return "";
    const v = fields.object.get(pk) orelse return "";
    return switch (v) {
        .string => |s| s,
        .integer => |i| a.print("{d}", .{i}) catch "",
        else => "",
    };
}

fn rowsFromJsonArray(a: std.mem.Allocator, src: []const u8, pk: []const u8) !pl.Rows {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, src, .{});
    var out: pl.Rows = .empty;
    for (parsed.value.array.items) |item| {
        try out.append(a, .{ .key = keyOf(a, item, pk), .fields = item });
    }
    return out;
}

/// seq: whole table via gina_all, filter in Zig (the brute-force leaf).
/// index: pushdown via gina_select (where + optional order).
fn leafScan(ctx_ptr: *anyopaque, table: []const u8, conj: []const pl.Pred, kind: pl.ScanKind, order_by: ?[]const u8, a: std.mem.Allocator) anyerror!pl.Rows {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_ptr));
    const t = ctx.cat.find(table) orelse return error.UnknownTable;
    if (kind == .seq) {
        const all = try ctx.db.all(table);
        defer all.free();
        const rows = try rowsFromJsonArray(a, all.span(), t.pk);
        var out: pl.Rows = .empty;
        for (rows.items) |row| {
            if (pl.conjMatches(conj, row.fields)) try out.append(a, row);
        }
        if (order_by) |col| {
            try sortRows(&out, col, t.pk);
        }
        return out;
    }
    const sel_json = try selectJson(a, conj, order_by);
    const res = try ctx.db.select(table, sel_json);
    defer res.free();
    return rowsFromJsonArray(a, res.span(), t.pk);
}

fn leafKnn(ctx_ptr: *anyopaque, table: []const u8, col: []const u8, k: u32, a: std.mem.Allocator) anyerror!pl.Rows {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_ptr));
    const res = try ctx.db.knn(table, col, ctx.knn_vec, k, .cosine);
    defer res.free();
    const parsed = try std.json.parseFromSlice(std.json.Value, a, res.span(), .{});
    var out: pl.Rows = .empty;
    for (parsed.value.array.items) |item| {
        const key = keyOf(a, item, "key");
        const score: ?f64 = if (item == .object) sc: {
            const sv = item.object.get("score") orelse break :sc null;
            break :sc switch (sv) {
                .integer => |i| @as(f64, @floatFromInt(i)),
                .float => |f| f,
                else => null,
            };
        } else null;
        try out.append(a, .{ .key = key, .score = score, .fields = item });
    }
    return out;
}

fn leafFts(ctx_ptr: *anyopaque, table: []const u8, col: []const u8, terms: []const u8, limit: u32, a: std.mem.Allocator) anyerror!pl.Rows {
    const ctx: *Ctx = @ptrCast(@alignCast(ctx_ptr));
    const t = ctx.cat.find(table) orelse return error.UnknownTable;
    const res = try ctx.db.search(table, col, terms, limit);
    defer res.free();
    return rowsFromJsonArray(a, res.span(), t.pk);
}

fn sortRows(rows: *pl.Rows, col: []const u8, fallback: []const u8) !void {
    const Less = struct {
        col: []const u8,
        fallback: []const u8,
        fn sortKey(self: @This(), row: pl.Row) []const u8 {
            if (row.fields == .object) {
                if (row.fields.object.get(self.col)) |v| {
                    if (v == .string) return v.string;
                }
            }
            return if (std.mem.eql(u8, row.key, "")) self.fallback else row.key;
        }
        fn less(self: @This(), x: pl.Row, y: pl.Row) bool {
            return std.mem.order(u8, self.sortKey(x), self.sortKey(y)) == .lt;
        }
    };
    std.mem.sort(pl.Row, rows.items, Less{ .col = col, .fallback = fallback }, Less.less);
}

// ---------------------------------------------------------------------------
// select JSON (engine query language, cabi.h)
// ---------------------------------------------------------------------------

fn jsonStr(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.append(a, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(a, "\\\""),
            '\\' => try buf.appendSlice(a, "\\\\"),
            '\n' => try buf.appendSlice(a, "\\n"),
            else => try buf.append(a, ch),
        }
    }
    try buf.append(a, '"');
    return buf.items;
}

fn predJson(a: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), p: pl.Pred) !void {
    const op = switch (p.cmp) {
        .eq => "eq",
        .ne => "ne",
        .gt => "gt",
        .ge => "ge",
        .lt => "lt",
        .le => "le",
        .between => "between",
    };
    const col = try jsonStr(a, p.col);
    try buf.appendSlice(a, try a.print("{{\"op\":\"{s}\",\"col\":{s}", .{ op, col }));
    switch (p.cmp) {
        .between => {
            switch (p.a) {
                .int => |i| try buf.appendSlice(a, try a.print(",\"lo\":{d},\"hi\":{d}", .{ i, p.b.int })),
                .flt => |f| try buf.appendSlice(a, try a.print(",\"lo\":{d},\"hi\":{d}", .{ f, p.b.flt })),
                .text => |t| try buf.appendSlice(a, try a.print(",\"lo\":{s},\"hi\":{s}", .{ try jsonStr(a, t), try jsonStr(a, p.b.text) })),
            }
        },
        else => {
            switch (p.a) {
                .int => |i| try buf.appendSlice(a, try a.print(",\"val\":{d}", .{i})),
                .flt => |f| try buf.appendSlice(a, try a.print(",\"val\":{d}", .{f})),
                .text => |t| try buf.appendSlice(a, try a.print(",\"val\":{s}", .{try jsonStr(a, t)})),
            }
        },
    }
    try buf.append(a, '}');
}

/// Build the gina_select query JSON for a conjunction (+ optional order).
fn selectJson(a: std.mem.Allocator, conj: []const pl.Pred, order_by: ?[]const u8) ![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.appendSlice(a, "{\"where\":");
    if (conj.len == 0) {
        try buf.appendSlice(a, "{}");
    } else if (conj.len == 1) {
        try predJson(a, &buf, conj[0]);
    } else {
        try buf.appendSlice(a, "{\"op\":\"and\",\"args\":[");
        for (conj, 0..) |p, i| {
            if (i > 0) try buf.append(a, ',');
            try predJson(a, &buf, p);
        }
        try buf.append(a, ']');
        try buf.append(a, '}');
    }
    if (order_by) |col| {
        try buf.appendSlice(a, try a.print(",\"order\":[{{\"col\":{s},\"desc\":false}}]", .{try jsonStr(a, col)}));
    }
    try buf.append(a, '}');
    return buf.items;
}

// ---------------------------------------------------------------------------
// Catalog from the live engine (stats in, nothing persisted — D6)
// ---------------------------------------------------------------------------

fn tableStatsFor(db: *gina.Database, a: std.mem.Allocator, name: []const u8) !pl.TableStats {
    const t = try a.dupeSentinel(u8, name, 0);
    const sp = gina_schema(db.h, t.ptr) orelse return error.SchemaUnavailable;
    const sj = gina.Json{ .ptr = sp };
    defer sj.free();
    const parsed = try std.json.parseFromSlice(std.json.Value, a, sj.span(), .{});
    const root = parsed.value;
    var indexed: std.ArrayListUnmanaged([]const u8) = .empty;
    if (root.object.get("indexes")) |ix| {
        for (ix.array.items) |v| try indexed.append(a, v.string);
    }
    var fts_cols: std.ArrayListUnmanaged([]const u8) = .empty;
    if (root.object.get("columns")) |cols| {
        for (cols.array.items) |c| {
            const ftsv = c.object.get("fts") orelse continue;
            if (ftsv == .bool and ftsv.bool) {
                try fts_cols.append(a, c.object.get("name").?.string);
            }
        }
    }
    return .{
        .name = name,
        .rows = @intCast(try db.count(name)),
        .pk = if (root.object.get("primary_key")) |p| p.string else "id",
        .indexed = indexed.items,
        .fts_cols = fts_cols.items,
    };
}

// ---------------------------------------------------------------------------
// Deterministic seed (b7-demo-data)
// ---------------------------------------------------------------------------

const ages = [_]i64{ 33, 36, 21, 45, 29, 51, 24, 38, 62, 19, 27, 41 };
const bios = [_][]const u8{
    "designed the database engine core",
    "database planner researcher",
    "student of systems",
    "database and index internals",
    "writes about databases and storage",
    "frontend engineer",
    "database reliability engineer",
    "graphics programmer",
    "database benchmark author",
    "mobile developer",
    "storage engine hacker",
    "database query optimizer fan",
};
const tags = [_][]const u8{ "gina", "db", "lite", "vector", "hybrid", "gina", "index", "db" };
const vecs = [_][3]f32{
    .{ 0.10, 0.20, 0.30 },
    .{ 0.90, 0.10, 0.00 },
    .{ 0.12, 0.20, 0.31 },
    .{ 0.50, 0.50, 0.50 },
    .{ 0.10, 0.20, 0.35 },
    .{ 0.15, 0.18, 0.29 },
    .{ 0.80, 0.20, 0.10 },
    .{ 0.30, 0.30, 0.40 },
};

fn pad2(a: std.mem.Allocator, comptime prefix: []const u8, i: usize) ![]const u8 {
    return a.print("{s}{d:0>2}", .{ prefix, i });
}

fn seed(db: *gina.Database, a: std.mem.Allocator) !void {
    try db.createTable("users", &.{
        .{ .name = "id", .type = .text, .nullable = false },
        .{ .name = "name", .type = .text },
        .{ .name = "email", .type = .text },
        .{ .name = "age", .type = .int },
        .{ .name = "bio", .type = .text, .fts = true },
    }, "id", &.{ "email", "age" });

    try db.createTable("media", &.{
        .{ .name = "id", .type = .text, .nullable = false },
        .{ .name = "tag", .type = .text },
        .{ .name = "vec", .type = .vector },
    }, "id", &.{"tag"});

    try db.createTable("owns", &.{
        .{ .name = "oid", .type = .text, .nullable = false },
        .{ .name = "user_id", .type = .text },
        .{ .name = "media_id", .type = .text },
    }, "oid", &.{ "user_id", "media_id" });

    for (0..12) |i| {
        const id = try pad2(a, "u", i + 1);
        const name = try a.print("user {d:0>2}", .{i + 1});
        const email = try a.print("{s}@db.io", .{id});
        const row = try a.print("{{\"id\":\"{s}\",\"name\":\"{s}\",\"email\":\"{s}\",\"age\":{d},\"bio\":\"{s}\"}}", .{ id, name, email, ages[i], bios[i] });
        try db.insert("users", row);
    }
    for (0..8) |i| {
        const id = try a.print("m{d}", .{i + 1});
        const row = try a.print("{{\"id\":\"{s}\",\"tag\":\"{s}\",\"vec\":{{\"$vec\":[{d:.2},{d:.2},{d:.2}]}}}}", .{ id, tags[i], vecs[i][0], vecs[i][1], vecs[i][2] });
        try db.insert("media", row);
    }
    for (0..15) |i| {
        const oid = try pad2(a, "o", i + 1);
        const uid = try pad2(a, "u", (i % 12) + 1);
        const mid = try a.print("m{d}", .{(i % 8) + 1});
        const row = try a.print("{{\"oid\":\"{s}\",\"user_id\":\"{s}\",\"media_id\":\"{s}\"}}", .{ oid, uid, mid });
        try db.insert("owns", row);
    }
    try db.checkpoint();
}

// ---------------------------------------------------------------------------
// Fixed query bank (the acceptance bank — do not reshape without updating
// the tests and docs)
// ---------------------------------------------------------------------------

const knn_vec = [_]f32{ 0.1, 0.2, 0.3 };

const c_email_u04 = [_]pl.Pred{pl.Pred.text("email", .eq, "u04@db.io")};
const c_age_mid = [_]pl.Pred{pl.Pred.range("age", 25, 40)};
const c_age_gt21 = [_]pl.Pred{pl.Pred.int("age", .gt, 21)};
const c_email_u05 = [_]pl.Pred{pl.Pred.text("email", .eq, "u05@db.io")};
const c_email_ne_u05 = [_]pl.Pred{pl.Pred.text("email", .ne, "u05@db.io")};
const c_nothing = [_]pl.Pred{};

const f_id_email_age = [_][]const u8{ "id", "email", "age" };
const f_id_age = [_][]const u8{ "id", "age" };
const f_hybrid = [_][]const u8{ "id", "email", "user_id", "key", "score" };
const f_owns = [_][]const u8{ "id", "email", "oid" };
const f_topk = [_][]const u8{ "id", "email", "key", "score" };
const f_fts = [_][]const u8{ "id", "email", "age", "oid" };

const BankEntry = struct {
    name: []const u8,
    q: pl.Query,
};

const bank = [_]BankEntry{
    .{ .name = "Q1 point select on secondary index (users.email eq)", .q = .{
        .nodes = &.{
            .{ .scan = .{ .table = "users", .conj = &c_email_u04 } },
            .{ .project = .{ .child = 0, .fields = &f_id_email_age } },
        },
        .root = 1,
    } },
    .{ .name = "Q2 range select on secondary index (users.age between)", .q = .{
        .nodes = &.{
            .{ .scan = .{ .table = "users", .conj = &c_age_mid } },
            .{ .project = .{ .child = 0, .fields = &f_id_age } },
        },
        .root = 1,
    } },
    .{ .name = "Q3 hybrid: KNN(media) |X| owns |X| users WHERE age>21", .q = .{
        .nodes = &.{
            .{ .knn = .{ .table = "media", .col = "vec", .k = 5, .dims = 3 } },
            .{ .scan = .{ .table = "owns", .conj = &c_nothing } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "key", .right_col = "media_id" } },
            .{ .scan = .{ .table = "users", .conj = &c_age_gt21 } },
            .{ .join = .{ .left = 2, .right = 3, .left_col = "user_id", .right_col = "id" } },
            .{ .project = .{ .child = 4, .fields = &f_hybrid } },
        },
        .root = 5,
    } },
    .{ .name = "Q4 hybrid: FTS(users.bio) |X| owns", .q = .{
        .nodes = &.{
            .{ .fts = .{ .table = "users", .col = "bio", .terms = "database", .limit = 10 } },
            .{ .scan = .{ .table = "owns", .conj = &c_nothing } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "id", .right_col = "user_id" } },
            .{ .project = .{ .child = 2, .fields = &f_fts } },
        },
        .root = 3,
    } },
    .{ .name = "Q5 index nested loop: users(email eq) |X| owns", .q = .{
        .nodes = &.{
            .{ .scan = .{ .table = "users", .conj = &c_email_u05 } },
            .{ .scan = .{ .table = "owns", .conj = &c_nothing } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "id", .right_col = "user_id" } },
            .{ .project = .{ .child = 2, .fields = &f_owns } },
        },
        .root = 3,
    } },
    .{ .name = "Q6 unselective predicate -> SeqScan+Filter (users.email ne)", .q = .{
        .nodes = &.{
            .{ .scan = .{ .table = "users", .conj = &c_email_ne_u05 } },
            .{ .project = .{ .child = 0, .fields = &f_id_email_age } },
        },
        .root = 1,
    } },
    .{ .name = "Q7 TopK over the hybrid join (KNN |X| owns |X| users)", .q = .{
        .nodes = &.{
            .{ .knn = .{ .table = "media", .col = "vec", .k = 5, .dims = 3 } },
            .{ .scan = .{ .table = "owns", .conj = &c_nothing } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "key", .right_col = "media_id" } },
            .{ .scan = .{ .table = "users", .conj = &c_age_gt21 } },
            .{ .join = .{ .left = 2, .right = 3, .left_col = "user_id", .right_col = "id" } },
            .{ .topk = .{ .child = 4, .k = 3 } },
            .{ .project = .{ .child = 5, .fields = &f_topk } },
        },
        .root = 6,
    } },
};

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init.Minimal) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded = std.Io.Threaded.init(a, .{ .environ = init.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var wbuf: [16384]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &wbuf);
    defer out.interface.flush() catch {};

    var args_it = std.process.Args.Iterator.init(init.args);
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    while (args_it.next()) |arg| try args.append(a, arg);
    const dir = if (args.items.len > 1) args.items[1] else "b7-demo-data";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var db = try gina.Database.open(dir, .{});
    defer db.close();

    try out.interface.print("{s} — B7 planner r1 (zig 0.17) — database: {s}\n", .{ gina.Database.version(), dir });
    try seed(&db, a);
    try out.interface.print("seeded: 12 users, 8 media, 15 owns (deterministic dataset)\n", .{});

    // live catalog
    var tables: std.ArrayListUnmanaged(pl.TableStats) = .empty;
    inline for (.{ "users", "media", "owns" }) |name| {
        try tables.append(a, try tableStatsFor(&db, a, name));
    }
    const cat = pl.Catalog{ .tables = tables.items };
    for (cat.tables) |t| {
        try out.interface.print("catalog: {s}[rows={d} pk={s} ix={s}]", .{ t.name, t.rows, t.pk, joinNames(a, t.indexed) catch "[]" });
        if (t.fts_cols.len > 0) {
            try out.interface.print(" fts={s}", .{joinNames(a, t.fts_cols) catch "[]"});
        }
        try out.interface.print("\n", .{});
    }
    try out.interface.print("\n", .{});

    var ctx = Ctx{ .db = &db, .a = a, .knn_vec = &knn_vec, .cat = cat };
    const leaves = pl.Leaves{
        .ctx = &ctx,
        .scan = leafScan,
        .knn = leafKnn,
        .fts = leafFts,
    };

    var failures: usize = 0;
    for (bank) |entry| {
        try out.interface.print("{s}\n", .{entry.name});

        // 1. plan + deterministic EXPLAIN (planned twice, byte-compared)
        const p1 = try pl.plan(a, entry.q, cat, .{});
        const e1 = try pl.explain(a, p1);
        const p2 = try pl.plan(a, entry.q, cat, .{});
        const e2 = try pl.explain(a, p2);
        const explain_ok = std.mem.eql(u8, e1, e2);
        if (!explain_ok) {
            failures += 1;
            try out.interface.print("  EXPLAIN NOT DETERMINISTIC\n", .{});
        }
        try out.interface.print("EXPLAIN:\n{s}", .{e1});

        // 2. acceptance: chosen cost <= 2x best enumerated cost
        const best = pl.bestPlanCost(cat, entry.q, .{});
        const ratio = p1.cost / @max(best, 1e-9);
        const within = ratio <= 2.0 + 1e-9;
        if (!within) failures += 1;
        try out.interface.print("cost {d:.1} | best enumerated {d:.1} | ratio {d:.2} {s}\n", .{
            p1.cost, best, ratio, if (within) "OK (<=2x)" else "FAIL",
        });

        // 3. execute the plan vs brute-force composition
        const plan_rows = try pl.execute(a, p1, leaves);
        const brute_rows = try pl.executeBrute(a, entry.q, leaves);
        const canon_plan = try pl.canonRows(a, plan_rows);
        const canon_brute = try pl.canonRows(a, brute_rows);
        const hs_plan = try pl.checksumRows(a, plan_rows);
        const hs_brute = try pl.checksumRows(a, brute_rows);
        const diff_ok = std.mem.eql(u8, canon_plan, canon_brute);
        if (!diff_ok) failures += 1;
        try out.interface.print("rows: {d} | checksum plan 0x{x:0>16}\n", .{ plan_rows.items.len, hs_plan });
        try out.interface.print("differential: {s} (brute rows {d}, checksum 0x{x:0>16})\n", .{
            if (diff_ok) "plan == brute OK" else "MISMATCH",
            brute_rows.items.len,
            hs_brute,
        });
        try out.interface.print("results: {s}\n\n", .{canon_plan});
    }

    try out.interface.print("EXPLAIN determinism: verified per query (two runs, byte-equal)\n", .{});
    if (failures == 0) {
        try out.interface.print("B7 planner demo OK ({d} queries, all within 2x, all differential matches)\n", .{bank.len});
    } else {
        try out.interface.print("B7 planner demo FAILED ({d} check(s) failed)\n", .{failures});
        return error.BankVerificationFailed;
    }
}

fn joinNames(a: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.append(a, '[');
    for (names, 0..) |n, i| {
        if (i > 0) try buf.append(a, ',');
        try buf.appendSlice(a, n);
    }
    try buf.append(a, ']');
    return buf.items;
}
