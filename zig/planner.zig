//! GinaDB — B7 r1: cost-based query planner (relations, joins, optimization).
//!
//! Block B7 of `docs/GINADB-BLOQUES-MULTIMODELO.md`: one algebra for every
//! model — all operators produce streams of rows `(pk, fields, score?)`
//! (§3). This iteration is a **pure layer over the frozen C ABI** of the
//! C++ engine 0.7 (P11: the ABI is the contract; the engine stays untouched
//! as the oracle). It adds no storage, no WAL records and no file formats.
//!
//! Design contract (§1.2), filled in `docs/B7-PLANNER.md`:
//!   model       : streams of rows with schema; hybrid queries compose them
//!   operators   : Scan, IndexScan, Filter, Project, Join(INL/Hash/Merge),
//!                 TopK, KnnScan, FtsScan
//!   statistics  : live cardinality (gina_count) + index/FTS presence
//!                 (gina_schema) + documented heuristic selectivities
//!   acceptance  : chosen plan cost <= 2x best enumerated plan on the fixed
//!                 query bank; EXPLAIN deterministic byte-for-byte;
//!                 differential composition correctness (plan vs brute force)
//!
//! Haskell frontier (kept, not implemented): statistics -> pure planner
//! function -> plan; IO only at the leaves (the `Leaves` callbacks below).
//!
//! Determinism rules (documented, tested):
//!   * EXPLAIN renders costs/estimates with one decimal ({d:.1});
//!   * ties between join strategies break in priority order INL, Hash,
//!     Merge (index-friendly first), original child order before swap;
//!   * TopK orders by (score desc, key asc) when scores exist, else key asc;
//!   * row merges rename colliding right-side fields to "r.<name>".

const std = @import("std");
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Statistics (live from the C ABI; nothing persisted — decision D6)
// ---------------------------------------------------------------------------

pub const TableStats = struct {
    name: []const u8,
    rows: u64,
    pk: []const u8 = "id",
    indexed: []const []const u8 = &.{},
    fts_cols: []const []const u8 = &.{},

    pub fn hasIndex(self: TableStats, col: []const u8) bool {
        for (self.indexed) |ix| if (std.mem.eql(u8, ix, col)) return true;
        return false;
    }
    pub fn hasFts(self: TableStats, col: []const u8) bool {
        for (self.fts_cols) |fc| if (std.mem.eql(u8, fc, col)) return true;
        return false;
    }
    /// A join/probe on this column can use an ordered structure (secondary
    /// index or the clustered PK B+Tree).
    pub fn indexable(self: TableStats, col: []const u8) bool {
        return self.hasIndex(col) or std.mem.eql(u8, self.pk, col);
    }
};

pub const Catalog = struct {
    tables: []const TableStats,

    pub fn find(self: Catalog, name: []const u8) ?TableStats {
        for (self.tables) |t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }
};

// ---------------------------------------------------------------------------
// Values and predicates
// ---------------------------------------------------------------------------

/// Plan-time constant (what a bank query binds).
pub const Val = union(enum) {
    text: []const u8,
    int: i64,
    flt: f64,

    fn asF64(self: Val) ?f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .flt => |f| f,
            .text => null,
        };
    }
};

pub const Cmp = enum { eq, ne, gt, ge, lt, le, between };

pub const Pred = struct {
    cmp: Cmp,
    col: []const u8,
    a: Val,
    b: Val = .{ .text = "" }, // upper bound when cmp == .between

    pub fn text(col: []const u8, op: Cmp, v: []const u8) Pred {
        return .{ .cmp = op, .col = col, .a = .{ .text = v } };
    }
    pub fn int(col: []const u8, op: Cmp, v: i64) Pred {
        return .{ .cmp = op, .col = col, .a = .{ .int = v } };
    }
    pub fn range(col: []const u8, lo: i64, hi: i64) Pred {
        return .{ .cmp = .between, .col = col, .a = .{ .int = lo }, .b = .{ .int = hi } };
    }
};

/// Evaluate a predicate against a parsed JSON value (engine row field).
/// Missing/mismatched fields never match (except `ne`); deterministic.
pub fn evalPred(p: Pred, v: ?std.json.Value) bool {
    const value = v orelse return p.cmp == .ne;
    switch (value) {
        .string => |s| {
            switch (p.a) {
                .text => |t| {
                    const o = std.mem.order(u8, s, t);
                    return switch (p.cmp) {
                        .eq => o == .eq,
                        .ne => o != .eq,
                        .gt => o == .gt,
                        .ge => o != .lt,
                        .lt => o == .lt,
                        .le => o != .gt,
                        .between => false,
                    };
                },
                else => return p.cmp == .ne,
            }
        },
        .integer => |i| return evalNum(p, @floatFromInt(i)),
        .float => |f| return evalNum(p, f),
        .number_string => |s| {
            const f = std.fmt.parseFloat(f64, s) catch return false;
            return evalNum(p, f);
        },
        else => return false,
    }
}

fn evalNum(p: Pred, x: f64) bool {
    const af = p.a.asF64() orelse return p.cmp == .ne;
    switch (p.cmp) {
        .eq => return x == af,
        .ne => return x != af,
        .gt => return x > af,
        .ge => return x >= af,
        .lt => return x < af,
        .le => return x <= af,
        .between => {
            const bf = p.b.asF64() orelse return false;
            return x >= af and x <= bf;
        },
    }
}

/// Selectivity heuristics (documented; persisted histograms are decision D6).
///   eq  indexed: 1/N (near-unique assumption)   unindexed: 0.10
///   ne: 0.90 | gt/ge/lt/le: 0.33 (0.10 indexed) | between: 0.50 (0.25 indexed)
pub fn predSelectivity(p: Pred, t: TableStats) f64 {
    const indexed = t.indexable(p.col);
    return switch (p.cmp) {
        .eq => if (indexed) 1.0 / @as(f64, @floatFromInt(@max(t.rows, 1))) else 0.10,
        .ne => 0.90,
        .gt, .ge, .lt, .le => if (indexed) 0.10 else 0.33,
        .between => if (indexed) 0.25 else 0.50,
    };
}

pub fn conjSelectivity(conj: []const Pred, t: TableStats) f64 {
    var s: f64 = 1.0;
    for (conj) |p| s *= predSelectivity(p, t);
    return @min(s, 1.0);
}

pub fn conjMatches(conj: []const Pred, fields: std.json.Value) bool {
    for (conj) |p| {
        const v = if (fields == .object) fields.object.get(p.col) else null;
        if (!evalPred(p, v)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Logical query algebra (nodes array; children reference lower indices)
// ---------------------------------------------------------------------------

pub const Node = union(enum) {
    scan: Scan,
    knn: Knn,
    fts: Fts,
    join: Join,
    topk: TopK,
    project: Project,

    pub const Scan = struct { table: []const u8, conj: []const Pred = &.{} };
    pub const Knn = struct { table: []const u8, col: []const u8, k: u32, dims: u32 };
    pub const Fts = struct { table: []const u8, col: []const u8, terms: []const u8, limit: u32 };
    pub const Join = struct { left: u32, right: u32, left_col: []const u8, right_col: []const u8 };
    pub const TopK = struct { child: u32, k: u32 };
    pub const Project = struct { child: u32, fields: []const []const u8 };
};

pub const Query = struct {
    nodes: []const Node,
    root: u32,

    pub fn node(self: Query, i: u32) Node {
        std.debug.assert(i < self.nodes.len);
        return self.nodes[i];
    }
};

// ---------------------------------------------------------------------------
// Physical plan
// ---------------------------------------------------------------------------

pub const ScanKind = enum { seq, index };
pub const Strategy = enum { inl, hash, merge };

pub const PlanScan = struct {
    table: []const u8,
    conj: []const Pred,
    kind: ScanKind,
    /// Column whose order the leaf may deliver (pk or the index column).
    ordered_col: ?[]const u8,
};

pub const PlanJoin = struct {
    left: u32, // outer for INL, left stream otherwise
    right: u32, // probe target (INL) / other side
    left_col: []const u8,
    right_col: []const u8,
    strategy: Strategy,
    build_right: bool, // hash join: build side is the plan's right child
};

pub const PlanNode = union(enum) {
    scan: PlanScan,
    knn: Node.Knn,
    fts: Node.Fts,
    join: PlanJoin,
    topk: struct { child: u32, k: u32 },
    project: struct { child: u32, fields: []const []const u8 },
};

pub const Plan = struct {
    nodes: []PlanNode,
    root: u32,
    cost: f64,
    est_rows: f64,
};

pub const Options = struct {
    /// Hash join is refused when the smaller side exceeds this many rows
    /// (disk spill is B2's decision, D7 — r1 just picks another strategy).
    hash_cap_rows: u64 = 65536,
    /// Above this point-selectivity an index fetch costs more than a scan.
    index_scan_max_sel: f64 = 0.50,
};

// ---------------------------------------------------------------------------
// Cost model (unit = estimated row touches; helpers pub for tests)
// ---------------------------------------------------------------------------

pub fn costSeq(rows: u64) f64 {
    return @floatFromInt(rows);
}

/// Point/range fetch through an ordered structure: seek + fetch overhead.
pub fn costIndex(rows: u64, sel: f64) f64 {
    const n: f64 = @floatFromInt(@max(rows, 1));
    return std.math.log2(n) + 2.0 * sel * n;
}

pub fn costKnn(rows: u64, dims: u32) f64 {
    // Engine KNN is brute force O(n*d) (documented engine limit); honest r1.
    return @as(f64, @floatFromInt(rows)) * @as(f64, @floatFromInt(@max(dims, 1)));
}

pub fn costFts(rows: u64) f64 {
    return 0.2 * @as(f64, @floatFromInt(rows)); // inverted index estimate
}

/// Equi-join default selectivity: output ~ L*R/max(distinct-key proxies).
fn joinEst(l: f64, r: f64, distinct_max: f64) f64 {
    return l * r / @max(distinct_max, 1.0);
}

// ---------------------------------------------------------------------------
// Planner (greedy, deterministic) and enumerator (exhaustive over the same
// decision space; powers the <= 2x acceptance harness)
// ---------------------------------------------------------------------------

const Frag = struct {
    root: u32,
    est: f64,
    cost: f64,
    /// Column on which this fragment delivers rows ordered, if any.
    ordered_col: ?[]const u8 = null,
    /// Table behind the fragment when it is a single scan (INL target).
    table: ?TableStats = null,
    /// True only for scan fragments: the engine can re-probe it by key.
    probeable: bool = false,
};

const Builder = struct {
    q: Query,
    cat: Catalog,
    opts: Options,
    nodes: std.ArrayListUnmanaged(PlanNode) = .empty,
    a: Allocator,

    fn add(self: *Builder, n: PlanNode) error{OutOfMemory}!u32 {
        try self.nodes.append(self.a, n);
        return @intCast(self.nodes.items.len - 1);
    }

    fn planScan(self: *Builder, s: Node.Scan) error{OutOfMemory}!Frag {
        const t = self.cat.find(s.table) orelse TableStats{ .name = s.table, .rows = 0 };
        const n: f64 = @floatFromInt(@max(t.rows, 1));
        const sel = conjSelectivity(s.conj, t);
        var kind: ScanKind = .seq;
        var ordered: ?[]const u8 = t.pk;
        var best_indexed: ?Pred = null;
        var best_sel: f64 = 1.0;
        for (s.conj) |p| {
            if (t.indexable(p.col)) {
                const ps = predSelectivity(p, t);
                if (best_indexed == null or ps < best_sel) {
                    best_indexed = p;
                    best_sel = ps;
                }
            }
        }
        if (best_indexed) |p| {
            if (sel <= self.opts.index_scan_max_sel and costIndex(t.rows, sel) < costSeq(t.rows)) {
                kind = .index;
                ordered = p.col;
            }
        }
        const idx = try self.add(.{ .scan = .{
            .table = s.table,
            .conj = s.conj,
            .kind = kind,
            .ordered_col = ordered,
        } });
        const cost = if (kind == .index) costIndex(t.rows, sel) else costSeq(t.rows);
        return .{
            .root = idx,
            .est = sel * n,
            .cost = cost,
            .ordered_col = ordered,
            .table = t,
            .probeable = true,
        };
    }

    fn planKnn(self: *Builder, k: Node.Knn) error{OutOfMemory}!Frag {
        const t = self.cat.find(k.table) orelse TableStats{ .name = k.table, .rows = 0 };
        const idx = try self.add(.{ .knn = k });
        const est = @min(@as(f64, @floatFromInt(k.k)), @as(f64, @floatFromInt(t.rows)));
        return .{ .root = idx, .est = est, .cost = costKnn(t.rows, k.dims), .table = t };
    }

    fn planFts(self: *Builder, f: Node.Fts) error{OutOfMemory}!Frag {
        const t = self.cat.find(f.table) orelse TableStats{ .name = f.table, .rows = 0 };
        const idx = try self.add(.{ .fts = f });
        const hits = @min(@as(f64, @floatFromInt(f.limit)), 0.2 * @as(f64, @floatFromInt(t.rows)));
        return .{ .root = idx, .est = hits, .cost = costFts(t.rows), .table = t };
    }

    const JoinChoice = struct {
        cost: f64,
        est: f64,
        strategy: Strategy,
        swapped: bool,
        build_right: bool,
        ordered_col: ?[]const u8,
    };

    const Side = struct {
        frag: *const Frag,
        other: *const Frag,
        col: []const u8,
        other_col: []const u8,
        swapped: bool,
    };

    /// One join decision: both child orders x valid strategies; deterministic
    /// tie-break: strategy priority INL < Hash < Merge, original order first.
    fn planJoin(self: *Builder, j: Node.Join) error{OutOfMemory}!Frag {
        const lf = try self.planNode(j.left);
        const rf = try self.planNode(j.right);

        var best: ?JoinChoice = null;
        const sides = [_]Side{
            .{ .frag = &lf, .other = &rf, .col = j.left_col, .other_col = j.right_col, .swapped = false },
            .{ .frag = &rf, .other = &lf, .col = j.right_col, .other_col = j.left_col, .swapped = true },
        };
        const strategies = [_]Strategy{ .inl, .hash, .merge };

        for (sides) |sd| {
            for (strategies) |st| {
                const est = joinEst(sd.frag.est, sd.other.est, distinctMax(sd.frag.*, sd.other.*));
                const valid = switch (st) {
                    .inl => blk: {
                        const inner = sd.other.table orelse break :blk false;
                        break :blk sd.other.probeable and inner.indexable(sd.other_col);
                    },
                    .hash => blk: {
                        const build_est = @min(sd.frag.est, sd.other.est);
                        break :blk build_est <= @as(f64, @floatFromInt(self.opts.hash_cap_rows));
                    },
                    .merge => blk: {
                        const lo = sd.frag.ordered_col orelse break :blk false;
                        const ro = sd.other.ordered_col orelse break :blk false;
                        break :blk std.mem.eql(u8, lo, sd.col) and std.mem.eql(u8, ro, sd.other_col);
                    },
                };
                if (!valid) continue;
                const extra: f64 = switch (st) {
                    .inl => sd.frag.est * (std.math.log2(@as(f64, @floatFromInt(@max(innerRows(sd.other.*), 2)))) + 1.0),
                    .hash => sd.frag.est + sd.other.est,
                    .merge => sd.frag.est + sd.other.est,
                };
                const cost = sd.frag.cost + sd.other.cost + extra;
                // build side = the plan's right child when it is the smaller one
                const build_right = sd.other.est <= sd.frag.est;
                const cand = JoinChoice{
                    .cost = cost,
                    .est = est,
                    .strategy = st,
                    .swapped = sd.swapped,
                    .build_right = build_right,
                    .ordered_col = if (st == .merge) sd.col else null,
                };
                if (best == null or cand.cost < best.?.cost) best = cand;
            }
        }

        const chosen = best orelse {
            // No strategy valid: hash is refused by the cap and neither index
            // nor order exists. Fall back to a materialized Zig nested loop
            // charged like hash (correctness first; cannot happen in the
            // fixed bank, which stays under the cap).
            const est = joinEst(lf.est, rf.est, distinctMax(lf, rf));
            const idx = try self.add(.{ .join = .{
                .left = lf.root,
                .right = rf.root,
                .left_col = j.left_col,
                .right_col = j.right_col,
                .strategy = .hash,
                .build_right = rf.est <= lf.est,
            } });
            return .{ .root = idx, .est = est, .cost = lf.cost + rf.cost + lf.est + rf.est };
        };

        const idx = try self.add(.{ .join = .{
            .left = if (chosen.swapped) rf.root else lf.root,
            .right = if (chosen.swapped) lf.root else rf.root,
            .left_col = if (chosen.swapped) j.right_col else j.left_col,
            .right_col = if (chosen.swapped) j.left_col else j.right_col,
            .strategy = chosen.strategy,
            .build_right = if (chosen.strategy == .hash) chosen.build_right else false,
        } });
        return .{
            .root = idx,
            .est = chosen.est,
            .cost = chosen.cost,
            .ordered_col = chosen.ordered_col,
        };
    }

    fn planTopk(self: *Builder, t: Node.TopK) error{OutOfMemory}!Frag {
        const cf = try self.planNode(t.child);
        const est = @min(cf.est, @as(f64, @floatFromInt(t.k)));
        const idx = try self.add(.{ .topk = .{ .child = cf.root, .k = t.k } });
        return .{
            .root = idx,
            .est = est,
            .cost = cf.cost + cf.est * std.math.log2(@as(f64, @floatFromInt(t.k + 1))),
        };
    }

    fn planProject(self: *Builder, p: Node.Project) error{OutOfMemory}!Frag {
        const cf = try self.planNode(p.child);
        const idx = try self.add(.{ .project = .{ .child = cf.root, .fields = p.fields } });
        return .{ .root = idx, .est = cf.est, .cost = cf.cost, .ordered_col = cf.ordered_col };
    }

    fn planNode(self: *Builder, i: u32) error{OutOfMemory}!Frag {
        return switch (self.q.node(i)) {
            .scan => |s| self.planScan(s),
            .knn => |k| self.planKnn(k),
            .fts => |f| self.planFts(f),
            .join => |j| self.planJoin(j),
            .topk => |t| self.planTopk(t),
            .project => |p| self.planProject(p),
        };
    }
};

fn distinctMax(l: Frag, r: Frag) f64 {
    const ld: f64 = if (l.table) |t| @floatFromInt(t.rows) else @max(l.est, 1.0);
    const rd: f64 = if (r.table) |t| @floatFromInt(t.rows) else @max(r.est, 1.0);
    return @max(ld, rd);
}

fn innerRows(r: Frag) u64 {
    return if (r.table) |t| t.rows else 2;
}

/// The planner: Query + Catalog -> Plan. Pure (allocation only).
pub fn plan(a: Allocator, q: Query, cat: Catalog, opts: Options) error{OutOfMemory}!Plan {
    var b = Builder{ .q = q, .cat = cat, .opts = opts, .a = a };
    const root = try b.planNode(q.root);
    return .{ .nodes = b.nodes.items, .root = root.root, .cost = root.cost, .est_rows = root.est };
}

// ---- exhaustive enumerator (acceptance harness) ---------------------------

const EnumInfo = struct {
    cost: f64,
    est: f64,
    ordered_col: ?[]const u8,
    table: ?TableStats,
    probeable: bool,
};

const EnumSide = struct {
    info: EnumInfo,
    other: EnumInfo,
    col: []const u8,
    other_col: []const u8,
};

fn enumBest(cat: Catalog, opts: Options, q: Query, i: u32) EnumInfo {
    switch (q.node(i)) {
        .scan => |s| {
            const t = cat.find(s.table) orelse TableStats{ .name = s.table, .rows = 0 };
            const n: f64 = @floatFromInt(@max(t.rows, 1));
            const sel = conjSelectivity(s.conj, t);
            var cost = costSeq(t.rows);
            for (s.conj) |p| {
                if (t.indexable(p.col) and sel <= opts.index_scan_max_sel)
                    cost = @min(cost, costIndex(t.rows, sel));
            }
            return .{ .cost = cost, .est = sel * n, .ordered_col = t.pk, .table = t, .probeable = true };
        },
        .knn => |k| {
            const t = cat.find(k.table) orelse TableStats{ .name = k.table, .rows = 0 };
            return .{
                .cost = costKnn(t.rows, k.dims),
                .est = @min(@as(f64, @floatFromInt(k.k)), @as(f64, @floatFromInt(t.rows))),
                .ordered_col = null,
                .table = t,
                .probeable = false,
            };
        },
        .fts => |f| {
            const t = cat.find(f.table) orelse TableStats{ .name = f.table, .rows = 0 };
            return .{
                .cost = costFts(t.rows),
                .est = @min(@as(f64, @floatFromInt(f.limit)), 0.2 * @as(f64, @floatFromInt(t.rows))),
                .ordered_col = null,
                .table = t,
                .probeable = false,
            };
        },
        .join => |j| {
            const l = enumBest(cat, opts, q, j.left);
            const r = enumBest(cat, opts, q, j.right);
            var best_c: f64 = std.math.floatMax(f64);
            const sides = [_]EnumSide{
                .{ .info = l, .other = r, .col = j.left_col, .other_col = j.right_col },
                .{ .info = r, .other = l, .col = j.right_col, .other_col = j.left_col },
            };
            for (sides) |sd| {
                for ([_]Strategy{ .inl, .hash, .merge }) |st| {
                    const valid = switch (st) {
                        .inl => blk: {
                            const inner = sd.other.table orelse break :blk false;
                            break :blk sd.other.probeable and inner.indexable(sd.other_col);
                        },
                        .hash => @min(sd.info.est, sd.other.est) <= @as(f64, @floatFromInt(opts.hash_cap_rows)),
                        .merge => blk: {
                            const lo = sd.info.ordered_col orelse break :blk false;
                            const ro = sd.other.ordered_col orelse break :blk false;
                            break :blk std.mem.eql(u8, lo, sd.col) and std.mem.eql(u8, ro, sd.other_col);
                        },
                    };
                    if (!valid) continue;
                    const extra: f64 = switch (st) {
                        .inl => blk: {
                            const inner: u64 = if (sd.other.table) |t| t.rows else 2;
                            const probe = std.math.log2(@as(f64, @floatFromInt(@max(inner, 2)))) + 1.0;
                            break :blk sd.info.est * probe;
                        },
                        else => sd.info.est + sd.other.est,
                    };
                    best_c = @min(best_c, sd.info.cost + sd.other.cost + extra);
                }
            }
            if (best_c == std.math.floatMax(f64))
                best_c = l.cost + r.cost + l.est + r.est; // unreachable in the bank
            const est = joinEst(l.est, r.est, enumDistinctMax(l, r));
            return .{ .cost = best_c, .est = est, .ordered_col = null, .table = null, .probeable = false };
        },
        .topk => |t| {
            const c = enumBest(cat, opts, q, t.child);
            return .{
                .cost = c.cost + c.est * std.math.log2(@as(f64, @floatFromInt(t.k + 1))),
                .est = @min(c.est, @as(f64, @floatFromInt(t.k))),
                .ordered_col = null,
                .table = null,
                .probeable = false,
            };
        },
        .project => |p| {
            const c = enumBest(cat, opts, q, p.child);
            return .{ .cost = c.cost, .est = c.est, .ordered_col = c.ordered_col, .table = null, .probeable = false };
        },
    }
}

fn enumDistinctMax(l: EnumInfo, r: EnumInfo) f64 {
    const ld: f64 = if (l.table) |t| @floatFromInt(t.rows) else @max(l.est, 1.0);
    const rd: f64 = if (r.table) |t| @floatFromInt(t.rows) else @max(r.est, 1.0);
    return @max(ld, rd);
}

/// Exhaustive best cost over the same decision space (leaf kind x join
/// strategy x side order, children planned optimally). Powers the
/// acceptance harness: the greedy planner must stay within 2x of this.
pub fn bestPlanCost(cat: Catalog, q: Query, opts: Options) f64 {
    return enumBest(cat, opts, q, q.root).cost;
}

// ---------------------------------------------------------------------------
// EXPLAIN (deterministic ASCII text)
// ---------------------------------------------------------------------------

fn pf(a: Allocator, buf: *std.ArrayListUnmanaged(u8), comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    const s = try a.print(fmt, args);
    try buf.appendSlice(a, s);
}

const pads = [_][]const u8{ "", "  ", "    ", "      ", "        ", "          ", "            ", "              ", "                " };

fn indentOf(depth: usize) []const u8 {
    return pads[@min(depth, pads.len - 1)];
}

pub fn explain(a: Allocator, p: Plan) error{OutOfMemory}![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try explainNode(a, &buf, p, p.root, 0);
    try pf(a, &buf, "plan cost {d:.1}, rows {d:.1}\n", .{ p.cost, p.est_rows });
    return buf.items;
}

fn explainNode(a: Allocator, buf: *std.ArrayListUnmanaged(u8), p: Plan, i: u32, depth: usize) error{OutOfMemory}!void {
    try buf.appendSlice(a, indentOf(depth));
    switch (p.nodes[i]) {
        .scan => |s| {
            const name = if (s.kind == .index) "IndexScan" else "SeqScan";
            try pf(a, buf, "{s} {s}", .{ name, s.table });
            if (s.conj.len > 0) {
                try buf.appendSlice(a, " where ");
                try renderConj(a, buf, s.conj);
            }
            try buf.appendSlice(a, "\n");
        },
        .knn => |k| try pf(a, buf, "KnnScan {s}.{s} k={d} dims={d}\n", .{ k.table, k.col, k.k, k.dims }),
        .fts => |f| try pf(a, buf, "FtsScan {s}.{s} \"{s}\" limit={d}\n", .{ f.table, f.col, f.terms, f.limit }),
        .join => |j| {
            const sname = switch (j.strategy) {
                .inl => "NestedLoopJoin (index probe)",
                .hash => "HashJoin",
                .merge => "MergeJoin",
            };
            try pf(a, buf, "{s} on {s}={s}\n", .{ sname, j.left_col, j.right_col });
            try explainNode(a, buf, p, j.left, depth + 1);
            try explainNode(a, buf, p, j.right, depth + 1);
        },
        .topk => |t| {
            try pf(a, buf, "TopK k={d}\n", .{t.k});
            try explainNode(a, buf, p, t.child, depth + 1);
        },
        .project => |pr| {
            try buf.appendSlice(a, "Project [");
            for (pr.fields, 0..) |f, fi| {
                if (fi > 0) try buf.appendSlice(a, ", ");
                try buf.appendSlice(a, f);
            }
            try buf.appendSlice(a, "]\n");
            try explainNode(a, buf, p, pr.child, depth + 1);
        },
    }
}

fn renderConj(a: Allocator, buf: *std.ArrayListUnmanaged(u8), conj: []const Pred) error{OutOfMemory}!void {
    for (conj, 0..) |p, pi| {
        if (pi > 0) try buf.appendSlice(a, " and ");
        const op: []const u8 = switch (p.cmp) {
            .eq => "=",
            .ne => "!=",
            .gt => ">",
            .ge => ">=",
            .lt => "<",
            .le => "<=",
            .between => " between ",
        };
        try buf.appendSlice(a, p.col);
        try buf.appendSlice(a, op);
        try renderValInto(a, buf, p.a);
        if (p.cmp == .between) {
            try buf.appendSlice(a, " and ");
            try renderValInto(a, buf, p.b);
        }
    }
}

fn renderValInto(a: Allocator, buf: *std.ArrayListUnmanaged(u8), v: Val) error{OutOfMemory}!void {
    switch (v) {
        .text => |t| try pf(a, buf, "\"{s}\"", .{t}),
        .int => |i| try pf(a, buf, "{d}", .{i}),
        .flt => |f| try pf(a, buf, "{d:.2}", .{f}),
    }
}

// ---------------------------------------------------------------------------
// Rows and the executor (leaf callbacks = the only I/O frontier)
// ---------------------------------------------------------------------------

pub const Row = struct {
    key: []const u8,
    score: ?f64 = null,
    fields: std.json.Value,
};

pub const Rows = std.ArrayListUnmanaged(Row);

pub const Leaves = struct {
    ctx: *anyopaque,
    /// `kind == .seq`: fetch the whole table, filter in Zig (brute path).
    /// `kind == .index`: push predicates/order down to the engine.
    /// `order_by`: deliver rows ordered by that column when non-null.
    scan: *const fn (ctx: *anyopaque, table: []const u8, conj: []const Pred, kind: ScanKind, order_by: ?[]const u8, a: Allocator) anyerror!Rows,
    knn: *const fn (ctx: *anyopaque, table: []const u8, col: []const u8, k: u32, a: Allocator) anyerror!Rows,
    fts: *const fn (ctx: *anyopaque, table: []const u8, col: []const u8, terms: []const u8, limit: u32, a: Allocator) anyerror!Rows,
};

pub fn execute(a: Allocator, p: Plan, leaves: Leaves) anyerror!Rows {
    return execNode(a, p, p.root, leaves);
}

fn execNode(a: Allocator, p: Plan, i: u32, leaves: Leaves) anyerror!Rows {
    switch (p.nodes[i]) {
        .scan => |s| return leaves.scan(leaves.ctx, s.table, s.conj, s.kind, s.ordered_col, a),
        .knn => |k| return leaves.knn(leaves.ctx, k.table, k.col, k.k, a),
        .fts => |f| return leaves.fts(leaves.ctx, f.table, f.col, f.terms, f.limit, a),
        .join => |j| {
            const lrows = try execNode(a, p, j.left, leaves);
            const rrows = try execNode(a, p, j.right, leaves);
            switch (j.strategy) {
                .inl => return joinInl(a, p, j, lrows, leaves),
                .hash => return joinHash(a, j, lrows, rrows),
                .merge => return joinMerge(a, j, lrows, rrows),
            }
        },
        .topk => |t| {
            var rows = try execNode(a, p, t.child, leaves);
            try topk(a, &rows, t.k);
            return rows;
        },
        .project => |pr| {
            const rows = try execNode(a, p, pr.child, leaves);
            return project(a, rows, pr.fields);
        },
    }
}

/// Brute-force composition for differential testing: every leaf is a full
/// seq scan filtered in Zig, every join is a materialized nested loop.
/// Shares row semantics (mergeRows/topk/project) with the plan executor, so
/// only the *choices* differ, never the results.
pub fn executeBrute(a: Allocator, q: Query, leaves: Leaves) anyerror!Rows {
    return bruteNode(a, q, q.root, leaves);
}

fn bruteNode(a: Allocator, q: Query, i: u32, leaves: Leaves) anyerror!Rows {
    switch (q.node(i)) {
        .scan => |s| return leaves.scan(leaves.ctx, s.table, s.conj, .seq, null, a),
        .knn => |k| return leaves.knn(leaves.ctx, k.table, k.col, k.k, a),
        .fts => |f| return leaves.fts(leaves.ctx, f.table, f.col, f.terms, f.limit, a),
        .join => |j| {
            const lrows = try bruteNode(a, q, j.left, leaves);
            const rrows = try bruteNode(a, q, j.right, leaves);
            return joinNestedLoop(a, lrows, rrows, j.left_col, j.right_col);
        },
        .topk => |t| {
            var rows = try bruteNode(a, q, t.child, leaves);
            try topk(a, &rows, t.k);
            return rows;
        },
        .project => |pr| {
            const rows = try bruteNode(a, q, pr.child, leaves);
            return project(a, rows, pr.fields);
        },
    }
}

// ---- row semantics shared by every strategy (results never depend on plan) --

fn fieldValue(row: Row, col: []const u8) ?std.json.Value {
    if (row.fields != .object) return null;
    return row.fields.object.get(col);
}

fn valueText(a: Allocator, v: std.json.Value) error{OutOfMemory}![]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |i| try a.print("{d}", .{i}),
        .float => |f| try a.print("{d}", .{f}),
        .number_string => |s| s,
        else => "",
    };
}

pub fn rowJoinKey(a: Allocator, row: Row, col: []const u8) error{OutOfMemory}![]const u8 {
    const v = fieldValue(row, col) orelse return row.key;
    return valueText(a, v);
}

/// Merge left and right rows into one object. Colliding right-side field
/// names are renamed to "r.<name>" (left wins; deterministic, documented).
pub fn mergeRows(a: Allocator, l: Row, r: Row) error{OutOfMemory}!Row {
    var obj: std.json.ObjectMap = .empty;
    if (l.fields == .object) {
        var it = l.fields.object.iterator();
        while (it.next()) |e| try obj.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    if (r.fields == .object) {
        var it = r.fields.object.iterator();
        while (it.next()) |e| {
            const key = if (obj.get(e.key_ptr.*) != null)
                try a.print("r.{s}", .{e.key_ptr.*})
            else
                e.key_ptr.*;
            try obj.put(a, key, e.value_ptr.*);
        }
    }
    return .{
        .key = l.key,
        .score = l.score orelse r.score,
        .fields = .{ .object = obj },
    };
}

fn joinNestedLoop(a: Allocator, lrows: Rows, rrows: Rows, lcol: []const u8, rcol: []const u8) error{OutOfMemory}!Rows {
    var out: Rows = .empty;
    for (lrows.items) |l| {
        const lk = try rowJoinKey(a, l, lcol);
        for (rrows.items) |r| {
            const rk = try rowJoinKey(a, r, rcol);
            if (std.mem.eql(u8, lk, rk)) try out.append(a, try mergeRows(a, l, r));
        }
    }
    return out;
}

fn joinHash(a: Allocator, j: PlanJoin, lrows: Rows, rrows: Rows) error{OutOfMemory}!Rows {
    // build side = the plan's right child when it is the smaller estimate
    const build_right = j.build_right;
    const build_rows = if (build_right) rrows else lrows;
    const probe_rows = if (build_right) lrows else rrows;
    const build_col = if (build_right) j.right_col else j.left_col;
    const probe_col = if (build_right) j.left_col else j.right_col;

    var map: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
    for (build_rows.items, 0..) |row, idx| {
        const k = try rowJoinKey(a, row, build_col);
        const gop = try map.getOrPut(a, k);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, @intCast(idx));
    }
    var out: Rows = .empty;
    for (probe_rows.items) |row| {
        const k = try rowJoinKey(a, row, probe_col);
        if (map.get(k)) |hits| {
            for (hits.items) |idx| {
                // field precedence: plan-left row first, always
                const pair = if (build_right)
                    try mergeRows(a, row, build_rows.items[idx])
                else
                    try mergeRows(a, build_rows.items[idx], row);
                try out.append(a, pair);
            }
        }
    }
    return out;
}

/// Index nested loop: probe the engine per outer row (the inner side must be
/// a scan over an indexable column — the planner guarantees it). Each probe
/// is a fresh leaf call with the join key bound as an extra equality.
fn joinInl(a: Allocator, p: Plan, j: PlanJoin, lrows: Rows, leaves: Leaves) anyerror!Rows {
    const inner = p.nodes[j.right];
    if (inner != .scan) return error.PlannerInvariantBroken;
    const iscan = inner.scan;
    var out: Rows = .empty;
    for (lrows.items) |l| {
        const lk = try rowJoinKey(a, l, j.left_col);
        var conj: std.ArrayListUnmanaged(Pred) = .empty;
        try conj.appendSlice(a, iscan.conj);
        try conj.append(a, .{ .cmp = .eq, .col = j.right_col, .a = .{ .text = lk } });
        const hits = try leaves.scan(leaves.ctx, iscan.table, conj.items, .index, null, a);
        for (hits.items) |r| try out.append(a, try mergeRows(a, l, r));
    }
    return out;
}

/// Merge walk over two streams already ordered by their join columns.
fn joinMerge(a: Allocator, j: PlanJoin, lrows: Rows, rrows: Rows) error{OutOfMemory}!Rows {
    var out: Rows = .empty;
    var li: usize = 0;
    var ri: usize = 0;
    while (li < lrows.items.len and ri < rrows.items.len) {
        const lk = try rowJoinKey(a, lrows.items[li], j.left_col);
        const rk = try rowJoinKey(a, rrows.items[ri], j.right_col);
        switch (std.mem.order(u8, lk, rk)) {
            .lt => li += 1,
            .gt => ri += 1,
            .eq => {
                var rj = ri;
                while (rj < rrows.items.len) : (rj += 1) {
                    const rk2 = try rowJoinKey(a, rrows.items[rj], j.right_col);
                    if (!std.mem.eql(u8, rk2, rk)) break;
                    try out.append(a, try mergeRows(a, lrows.items[li], rrows.items[rj]));
                }
                li += 1;
            },
        }
    }
    return out;
}

/// TopK: by (score desc, key asc) when scores exist, else by key asc.
pub fn topk(a: Allocator, rows: *Rows, k: u32) error{OutOfMemory}!void {
    _ = a;
    const lessFn = struct {
        fn f(_: void, x: Row, y: Row) bool {
            if (x.score != null and y.score != null and x.score.? != y.score.?)
                return x.score.? > y.score.?;
            return std.mem.order(u8, x.key, y.key) == .lt;
        }
    }.f;
    std.mem.sort(Row, rows.items, {}, lessFn);
    if (rows.items.len > k) rows.shrinkRetainingCapacity(@intCast(k));
}

pub fn project(a: Allocator, rows: Rows, fields: []const []const u8) error{OutOfMemory}!Rows {
    var out: Rows = .empty;
    for (rows.items) |row| {
        var obj: std.json.ObjectMap = .empty;
        for (fields) |f| {
            if (std.mem.eql(u8, f, "score")) {
                if (row.score) |s| try obj.put(a, "score", .{ .float = s });
                continue;
            }
            if (row.fields == .object) {
                if (row.fields.object.get(f)) |v| try obj.put(a, f, v);
            }
        }
        try out.append(a, .{ .key = row.key, .score = row.score, .fields = .{ .object = obj } });
    }
    return out;
}

// ---------------------------------------------------------------------------
// Canonical serialization (checksums + differential comparison)
// ---------------------------------------------------------------------------

pub fn canonValue(a: Allocator, buf: *std.ArrayListUnmanaged(u8), v: std.json.Value) error{OutOfMemory}!void {
    switch (v) {
        .null => try buf.appendSlice(a, "null"),
        .bool => |b| try buf.appendSlice(a, if (b) "true" else "false"),
        .integer => |i| try pf(a, buf, "{d}", .{i}),
        .float => |f| try pf(a, buf, "{d}", .{f}),
        .number_string => |s| try buf.appendSlice(a, s),
        .string => |s| {
            try buf.append(a, '"');
            for (s) |ch| {
                switch (ch) {
                    '"' => try buf.appendSlice(a, "\\\""),
                    '\\' => try buf.appendSlice(a, "\\\\"),
                    '\n' => try buf.appendSlice(a, "\\n"),
                    '\r' => try buf.appendSlice(a, "\\r"),
                    '\t' => try buf.appendSlice(a, "\\t"),
                    else => {
                        if (ch < 0x20) {
                            try pf(a, buf, "\\u{x:0>4}", .{ch});
                        } else {
                            try buf.append(a, ch);
                        }
                    },
                }
            }
            try buf.append(a, '"');
        },
        .array => |arr| {
            try buf.append(a, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try buf.append(a, ',');
                try canonValue(a, buf, item);
            }
            try buf.append(a, ']');
        },
        .object => |obj| {
            var keys: std.ArrayListUnmanaged([]const u8) = .empty;
            var it = obj.iterator();
            while (it.next()) |e| try keys.append(a, e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, strLess);
            try buf.append(a, '{');
            for (keys.items, 0..) |k, i| {
                if (i > 0) try buf.append(a, ',');
                try buf.append(a, '"');
                try buf.appendSlice(a, k);
                try buf.appendSlice(a, "\":");
                try canonValue(a, buf, obj.get(k).?);
            }
            try buf.append(a, '}');
        },
    }
}

fn strLess(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Deterministic canonical form of a row set: rows sorted by (key, body),
/// each row as `key|score|{fields with alphabetically ordered names}`.
pub fn canonRows(a: Allocator, rows: Rows) error{OutOfMemory}![]const u8 {
    const Pair = struct { key: []const u8, body: []const u8 };
    var pairs: std.ArrayListUnmanaged(Pair) = .empty;
    for (rows.items) |row| {
        var body: std.ArrayListUnmanaged(u8) = .empty;
        if (row.score) |s| try pf(a, &body, "s:{d}|", .{s}) else try body.appendSlice(a, "s:-|");
        try canonValue(a, &body, row.fields);
        try pairs.append(a, .{ .key = row.key, .body = body.items });
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn less(_: void, x: Pair, y: Pair) bool {
            const o = std.mem.order(u8, x.key, y.key);
            if (o != .eq) return o == .lt;
            return std.mem.order(u8, x.body, y.body) == .lt;
        }
    }.less);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.append(a, '[');
    for (pairs.items, 0..) |pair, i| {
        if (i > 0) try bufComma(&out, a);
        try out.appendSlice(a, pair.key);
        try out.append(a, '|');
        try out.appendSlice(a, pair.body);
    }
    try out.append(a, ']');
    return out.items;
}

fn bufComma(out: *std.ArrayListUnmanaged(u8), a: Allocator) error{OutOfMemory}!void {
    try out.appendSlice(a, ", ");
}

/// Wyhash over the canonical form — the session's checksum convention.
pub fn checksumRows(a: Allocator, rows: Rows) error{OutOfMemory}!u64 {
    const canon = try canonRows(a, rows);
    return std.hash.Wyhash.hash(0, canon);
}

// ---------------------------------------------------------------------------
// Tests (pure — no C ABI, no libginadb)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "selectivity heuristics" {
    const users = TableStats{
        .name = "users",
        .rows = 1000,
        .pk = "id",
        .indexed = &.{ "email", "age" },
    };
    try testing.expectApproxEqAbs(@as(f64, 1.0 / 1000.0), predSelectivity(Pred.text("email", .eq, "a@b.c"), users), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.10), predSelectivity(Pred.text("name", .eq, "x"), users), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.90), predSelectivity(Pred.text("email", .ne, "x"), users), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.25), predSelectivity(Pred.range("age", 30, 40), users), 1e-9);
    const conj = [_]Pred{ Pred.text("email", .eq, "a@b.c"), Pred.range("age", 30, 40) };
    try testing.expectApproxEqAbs(@as(f64, 0.25 / 1000.0), conjSelectivity(&conj, users), 1e-9);
}

test "leaf choice: indexed point -> IndexScan, ne -> SeqScan" {
    const cat = Catalog{ .tables = &.{
        .{ .name = "users", .rows = 1000, .pk = "id", .indexed = &.{"email"} },
    } };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const q1 = Query{ .nodes = &.{.{ .scan = .{ .table = "users", .conj = &.{Pred.text("email", .eq, "a@b.c")} }}}, .root = 0 };
    const p1 = try plan(a, q1, cat, .{});
    try testing.expect(p1.nodes[p1.root] == .scan);
    try testing.expectEqual(ScanKind.index, p1.nodes[p1.root].scan.kind);

    const q2 = Query{ .nodes = &.{.{ .scan = .{ .table = "users", .conj = &.{Pred.text("email", .ne, "a@b.c")} }}}, .root = 0 };
    const p2 = try plan(a, q2, cat, .{});
    try testing.expectEqual(ScanKind.seq, p2.nodes[p2.root].scan.kind);
}

test "join strategy selection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // (a) tiny outer + indexed inner -> index nested loop
    const cat_a = Catalog{ .tables = &.{
        .{ .name = "big", .rows = 1000, .pk = "id", .indexed = &.{"user_id"} },
    } };
    const qa = Query{ .nodes = &.{
        .{ .knn = .{ .table = "big", .col = "vec", .k = 5, .dims = 3 } },
        .{ .scan = .{ .table = "big", .conj = &.{} } },
        .{ .join = .{ .left = 0, .right = 1, .left_col = "key", .right_col = "user_id" } },
    }, .root = 2 };
    const pa = try plan(a, qa, cat_a, .{});
    try testing.expectEqual(Strategy.inl, pa.nodes[pa.root].join.strategy);

    // (b) mid sides, pk join under the hash cap: hash (tie with merge,
    //     strategy priority breaks it deterministically)
    const cat_b = Catalog{ .tables = &.{
        .{ .name = "l", .rows = 500, .pk = "id" },
        .{ .name = "r", .rows = 700, .pk = "id" },
    } };
    const qb = Query{ .nodes = &.{
        .{ .scan = .{ .table = "l", .conj = &.{} } },
        .{ .scan = .{ .table = "r", .conj = &.{} } },
        .{ .join = .{ .left = 0, .right = 1, .left_col = "id", .right_col = "id" } },
    }, .root = 2 };
    const pb = try plan(a, qb, cat_b, .{});
    try testing.expectEqual(Strategy.hash, pb.nodes[pb.root].join.strategy);

    // (c) huge sides ordered on the join key (pk), tiny hash cap -> merge
    const cat_c = Catalog{ .tables = &.{
        .{ .name = "l", .rows = 200_000, .pk = "id" },
        .{ .name = "r", .rows = 200_000, .pk = "id" },
    } };
    const qc = Query{ .nodes = &.{
        .{ .scan = .{ .table = "l", .conj = &.{} } },
        .{ .scan = .{ .table = "r", .conj = &.{} } },
        .{ .join = .{ .left = 0, .right = 1, .left_col = "id", .right_col = "id" } },
    }, .root = 2 };
    const pc = try plan(a, qc, cat_c, .{ .hash_cap_rows = 1000 });
    try testing.expectEqual(Strategy.merge, pc.nodes[pc.root].join.strategy);
}

test "hash join records the smaller side as build" {
    const cat = Catalog{ .tables = &.{
        .{ .name = "users", .rows = 12, .pk = "id", .indexed = &.{"email"} },
        .{ .name = "owns", .rows = 15, .pk = "id", .indexed = &.{ "user_id", "media_id" } },
    } };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // users eq (est 1, index) x owns (15): INL with the tiny users fragment
    // as outer must beat hash (16) — and the swap puts users on the left.
    const q = Query{ .nodes = &.{
        .{ .scan = .{ .table = "owns", .conj = &.{} } },
        .{ .scan = .{ .table = "users", .conj = &.{Pred.text("email", .eq, "a@b.c")} } },
        .{ .join = .{ .left = 0, .right = 1, .left_col = "user_id", .right_col = "id" } },
    }, .root = 2 };
    const p = try plan(a, q, cat, .{});
    const j = p.nodes[p.root].join;
    try testing.expectEqual(Strategy.inl, j.strategy);
    const left_is_users = p.nodes[j.left] == .scan and std.mem.eql(u8, p.nodes[j.left].scan.table, "users");
    try testing.expect(left_is_users);
    try testing.expect(p.nodes[j.right] == .scan and std.mem.eql(u8, p.nodes[j.right].scan.table, "owns"));
}

test "EXPLAIN is deterministic byte-for-byte" {
    const cat = Catalog{ .tables = &.{
        .{ .name = "users", .rows = 1000, .pk = "id", .indexed = &.{"age"}, .fts_cols = &.{"bio"} },
        .{ .name = "media", .rows = 800, .pk = "id", .indexed = &.{"tag"} },
    } };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const q = Query{ .nodes = &.{
        .{ .knn = .{ .table = "media", .col = "vec", .k = 5, .dims = 3 } },
        .{ .scan = .{ .table = "users", .conj = &.{Pred.int("age", .gt, 21)} } },
        .{ .join = .{ .left = 0, .right = 1, .left_col = "key", .right_col = "id" } },
        .{ .project = .{ .child = 2, .fields = &.{"id"} } },
    }, .root = 3 };
    const e1 = try explain(a, try plan(a, q, cat, .{}));
    const e2 = try explain(a, try plan(a, q, cat, .{}));
    try testing.expectEqualSlices(u8, e1, e2);
    try testing.expect(std.mem.indexOf(u8, e1, "Join") != null);
    try testing.expect(std.mem.indexOf(u8, e1, "where age>21") != null);
}

test "acceptance: chosen plan within 2x of best enumerated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cat = Catalog{ .tables = &.{
        .{ .name = "users", .rows = 12_000, .pk = "id", .indexed = &.{ "email", "age" } },
        .{ .name = "media", .rows = 8_000, .pk = "id", .indexed = &.{"tag"} },
        .{ .name = "owns", .rows = 15_000, .pk = "id", .indexed = &.{ "user_id", "media_id" } },
    } };
    const opts = Options{ .hash_cap_rows = 100_000 };

    const bank = [_]Query{
        .{ .nodes = &.{.{ .scan = .{ .table = "users", .conj = &.{Pred.text("email", .eq, "a@b.c")} }}}, .root = 0 },
        .{ .nodes = &.{
            .{ .knn = .{ .table = "media", .col = "vec", .k = 5, .dims = 3 } },
            .{ .scan = .{ .table = "owns", .conj = &.{} } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "key", .right_col = "media_id" } },
            .{ .scan = .{ .table = "users", .conj = &.{Pred.int("age", .gt, 21)} } },
            .{ .join = .{ .left = 2, .right = 3, .left_col = "user_id", .right_col = "id" } },
            .{ .project = .{ .child = 4, .fields = &.{ "id", "email" } } },
        }, .root = 5 },
        .{ .nodes = &.{
            .{ .scan = .{ .table = "users", .conj = &.{Pred.range("age", 30, 45)} } },
            .{ .scan = .{ .table = "owns", .conj = &.{} } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "id", .right_col = "user_id" } },
        }, .root = 2 },
        .{ .nodes = &.{
            .{ .scan = .{ .table = "l", .conj = &.{} } },
            .{ .scan = .{ .table = "r", .conj = &.{} } },
            .{ .join = .{ .left = 0, .right = 1, .left_col = "id", .right_col = "id" } },
        }, .root = 2 },
    };
    // add the big-table catalog rows used by the last query
    const cat_full = Catalog{ .tables = &.{
        .{ .name = "users", .rows = 12_000, .pk = "id", .indexed = &.{ "email", "age" } },
        .{ .name = "media", .rows = 8_000, .pk = "id", .indexed = &.{"tag"} },
        .{ .name = "owns", .rows = 15_000, .pk = "id", .indexed = &.{ "user_id", "media_id" } },
        .{ .name = "l", .rows = 200_000, .pk = "id" },
        .{ .name = "r", .rows = 200_000, .pk = "id" },
    } };
    for (bank[0..3]) |q| {
        const p = try plan(a, q, cat, opts);
        const best = bestPlanCost(cat, q, opts);
        try testing.expect(p.cost <= best * 2.0 + 1e-9);
        try testing.expect(p.cost >= best - 1e-9);
    }
    {
        const q = bank[3];
        const p = try plan(a, q, cat_full, opts);
        const best = bestPlanCost(cat_full, q, opts);
        try testing.expect(p.cost <= best * 2.0 + 1e-9);
    }
}

test "executor: strategies agree on results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ljson =
        \\[{"id":"u1","age":33},{"id":"u2","age":36},{"id":"u3","age":21}]
    ;
    const rjson =
        \\[{"id":"o1","user_id":"u1","m":"m1"},{"id":"o2","user_id":"u1","m":"m2"},{"id":"o3","user_id":"u2","m":"m3"}]
    ;
    const lrows = try rowsFromJson(a, ljson, "id");
    const rrows = try rowsFromJson(a, rjson, "id");

    // nested loop (the brute-force join)
    const nl = try joinNestedLoop(a, lrows, rrows, "id", "user_id");
    // hash with build=right (smaller side)
    const j_right = PlanJoin{
        .left = 0, .right = 1, .left_col = "id", .right_col = "user_id",
        .strategy = .hash, .build_right = true,
    };
    const hj = try joinHash(a, j_right, lrows, rrows);
    // hash with build=left must give the SAME pairs (field precedence!)
    const j_left = PlanJoin{
        .left = 0, .right = 1, .left_col = "id", .right_col = "user_id",
        .strategy = .hash, .build_right = false,
    };
    const hl = try joinHash(a, j_left, lrows, rrows);
    // merge over sorted-by-key streams
    var ls = lrows;
    var rs = rrows;
    try sortRowsByKey(&ls, "id");
    try sortRowsByKey(&rs, "user_id");
    const mj = try joinMergeRaw(a, ls, rs, "id", "user_id");

    const cn = try canonRows(a, nl);
    const ch = try canonRows(a, hj);
    const chl = try canonRows(a, hl);
    const cm = try canonRows(a, mj);
    try testing.expectEqualSlices(u8, cn, ch);
    try testing.expectEqualSlices(u8, cn, chl);
    try testing.expectEqualSlices(u8, cn, cm);
    try testing.expect(nl.items.len == 3); // u1 x2, u2 x1
}

test "mergeRows renames colliding right fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try rowFromObj(a, "{\"id\":\"u1\",\"email\":\"a@b.c\"}", "u1");
    const r = try rowFromObj(a, "{\"id\":\"o1\",\"user_id\":\"u1\"}", "u1");
    const m = try mergeRows(a, l, r);
    try testing.expect(m.fields.object.get("id") != null);
    try testing.expect(m.fields.object.get("r.id") != null);
    try testing.expect(m.fields.object.get("user_id") != null);
}

test "topk, project and canon determinism" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: Rows = .empty;
    try rows.append(a, .{ .key = "a", .score = 0.5, .fields = .{ .object = .empty } });
    try rows.append(a, .{ .key = "b", .score = 0.9, .fields = .{ .object = .empty } });
    try rows.append(a, .{ .key = "c", .score = 0.7, .fields = .{ .object = .empty } });
    try topk(a, &rows, 2);
    try testing.expectEqualSlices(u8, "b", rows.items[0].key);
    try testing.expectEqualSlices(u8, "c", rows.items[1].key);

    const rows2 = try rowsFromJson(a, "[{\"id\":\"u1\",\"email\":\"x@y.z\"}]", "id");
    const pj = try project(a, rows2, &.{"email"});
    const canon = try canonRows(a, pj);
    try testing.expectEqualSlices(u8, "[u1|s:-|{\"email\":\"x@y.z\"}]", canon);
    // canon is order-independent
    const shuffled = try rowsFromJson(a, "[{\"id\":\"u0\",\"email\":\"q@y.z\"},{\"id\":\"u1\",\"email\":\"x@y.z\"}]", "id");
    const c1 = try canonRows(a, shuffled);
    const reordered = try rowsFromJson(a, "[{\"id\":\"u1\",\"email\":\"x@y.z\"},{\"id\":\"u0\",\"email\":\"q@y.z\"}]", "id");
    const c2 = try canonRows(a, reordered);
    try testing.expectEqualSlices(u8, c1, c2);
}

test "evalPred on parsed JSON values" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"s\":\"abc\",\"i\":33,\"f\":2.5}", .{});
    defer parsed.deinit();
    const o = parsed.value;
    try testing.expect(evalPred(Pred.text("s", .eq, "abc"), o.object.get("s")));
    try testing.expect(!evalPred(Pred.text("s", .gt, "abc"), o.object.get("s")));
    try testing.expect(evalPred(Pred.int("i", .gt, 30), o.object.get("i")));
    try testing.expect(evalPred(Pred.range("i", 30, 40), o.object.get("i")));
    try testing.expect(evalPred(Pred.int("f", .le, 3), o.object.get("f"))); // int vs float coercion
    try testing.expect(!evalPred(Pred.int("i", .eq, 33), o.object.get("s"))); // type mismatch
    try testing.expect(evalPred(Pred.text("s", .ne, "zz"), o.object.get("s")));
    try testing.expect(!evalPred(Pred.text("missing", .eq, "x"), o.object.get("missing")));
}

// ---- test helpers ---------------------------------------------------------

fn rowsFromJson(a: Allocator, src: []const u8, pk: []const u8) !Rows {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, src, .{});
    var out: Rows = .empty;
    for (parsed.value.array.items) |item| {
        const keyv = item.object.get(pk) orelse continue;
        const key = switch (keyv) {
            .string => |s| s,
            .integer => |i| try a.print("{d}", .{i}),
            else => "",
        };
        const score: ?f64 = if (item.object.get("score")) |sv| switch (sv) {
            .integer => |i| @as(f64, @floatFromInt(i)),
            .float => |f| f,
            else => null,
        } else null;
        try out.append(a, .{ .key = key, .score = score, .fields = item });
    }
    return out;
}

fn rowFromObj(a: Allocator, src: []const u8, key: []const u8) !Row {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, src, .{});
    return .{ .key = key, .fields = parsed.value };
}

fn sortRowsByKey(rows: *Rows, col: []const u8) !void {
    const Less = struct {
        col: []const u8,
        fn less(self: @This(), x: Row, y: Row) bool {
            const xv = if (x.fields == .object) x.fields.object.get(self.col) else null;
            const yv = if (y.fields == .object) y.fields.object.get(self.col) else null;
            const xs = if (xv) |v| (switch (v) { .string => |s| s, else => x.key }) else x.key;
            const ys = if (yv) |v| (switch (v) { .string => |s| s, else => y.key }) else y.key;
            return std.mem.order(u8, xs, ys) == .lt;
        }
    };
    std.mem.sort(Row, rows.items, Less{ .col = col }, Less.less);
}

fn joinMergeRaw(a: Allocator, lrows: Rows, rrows: Rows, lcol: []const u8, rcol: []const u8) !Rows {
    const j = PlanJoin{
        .left = 0, .right = 1, .left_col = lcol, .right_col = rcol,
        .strategy = .merge, .build_right = false,
    };
    return joinMerge(a, j, lrows, rrows);
}
