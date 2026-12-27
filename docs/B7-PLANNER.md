# B7 — Relaciones, joins y optimización (planner) — r1

Estado: **implementado y verificado** (Sesión 3). Este documento llena el
contrato §1.2 de `GINADB-BLOQUES-MULTIMODELO.md` para la primera iteración
(r1) del bloque B7 y es la referencia de diseño del código
(`zig/planner.zig`, `zig/query.zig`).

> B7 «vuelve "híbrido" al sistema»: sin él, cada modelo es una isla
> (§B7 del documento de bloques). r1 cierra la parte de B7 que puede
> construirse hoy sin reabrir decisiones: la **capa de composición** sobre
> la C ABI congelada del motor C++ 0.7 (P11). Nada de esto toca formatos,
> WAL ni el motor.

---

## 1. Contrato de bloque (§1.2), versión r1

| Ítem | Declaración |
|---|---|
| **Modelo** | Streams de filas `(pk, campos, score?)` — un solo algebra para todos los modelos (§3 del doc de bloques). La PK del stream es la PK del lado izquierdo tras cada join. |
| **Keyspaces** | Ninguno nuevo. Capa de solo lectura; no introduce `space_kind` ni claves. |
| **Registros WAL** | Ninguno nuevo. El planner no persiste nada: no hay kinds nuevos que versionar (P1/P8 intactos). |
| **Operadores** | `Scan`, `IndexScan`, `Filter` (conjunción), `Project`, `Join(INL/Hash/Merge)`, `TopK`, `KnnScan`, `FtsScan`. |
| **Estadísticas** | Cardenalidad viva (`gina_count`), presencia de índice/FTS y PK (`gina_schema`), selectividades heurísticas documentadas (§3). Reconstruidas al abrir; sin mantenimiento incremental (D6). |
| **Mantenimiento** | Ninguno: no hay estructuras persistidas del planner (compactación/GC del motor no cambian). |
| **Formato** | Los planes son objetos en memoria; `EXPLAIN` es texto determinista. No hay formato de archivo nuevo (P1 intacto). |
| **Pruebas** | 10 tests puros (`zig build test`); banco fijo de 7 consultas con harness ≤2× + EXPLAIN determinista + diferencial E2E con checksums (`gina-query`, §5). |

## 2. Arquitectura

```
            banco de consultas (query.zig)          tests (planner.zig)
                    │                                     │
  estadísticas vivas ▼ (gina_count + gina_schema)          │
             ┌─────────────┐   plan()      ┌───────────────▼─┐
  catálogo ─►│   planner   │──────────────►│  enumerador     │ (aceptación ≤2×:
  (stats)    │ (funciones  │   Plan        │  exhaustivo     │  mejor costo del
             │  puras)     │               └─────────────────┘  espacio r1)
             └─────┬───────┘
                   │ Plan                      executeBrute()
        execute()  ▼                              (composición
             ┌─────────────┐  EXPLAIN (texto      fuerza bruta:
             │  ejecutor    │  determinista)      scans + NLJ)
             └─────┬───────┘
                   │ Leaves (callbacks — la única frontera de I/O)
                   ▼
             C ABI congelada (libginadb.so): gina_select / gina_all /
             gina_knn / gina_search — motor C++ 0.7 intocado (P11)
```

**Por qué callbacks.** El planner y el ejecutor son funciones puras sobre
estadísticas y filas; el I/O vive solo en las hojas (`planner.Leaves`). La
misma frontera es la que necesitará el port con Haskell (sesiones
posteriores, no implementado): eventos/estadísticas → función pura → plan,
I/O solo en el borde. Nada de r1 reabre esa decisión.

## 3. Estadísticas y selectividades (heurísticas documentadas)

| Predicado | Selectividad |
|---|---|
| `eq` sobre columna ordenable (índice o PK) | `1/N` |
| `eq` sin índice | `0.10` |
| `ne` | `0.90` |
| `gt/ge/lt/le` | `0.10` indexado, `0.33` sin índice |
| `between` | `0.25` indexado, `0.50` sin índice |
| conjunción (AND) | producto, tope 1.0 |

El join equi estima salida `L·R/max(distintos_proxy)` con los ROWS de las
tablas subyacentes como proxy de claves distintas (r1 no conoce ndistinct
real; D6 lo aplaza al kernel Zig). Todas las estimaciones son
**deterministas**: mismas stats → mismo plan → mismo `EXPLAIN`.

## 4. Modelo de costos y decisiones

Unidad: *filas tocadas estimadas*.

| Operador | Coste |
|---|---|
| `SeqScan(t)` | `N` (filas de la tabla) |
| `IndexScan(t)` | `log2(N) + 2·sel·N` (búsqueda + lectura) — se elige si `sel ≤ 0.5` y sale más barato que el seq |
| `KnnScan(t)` | `N·dims` (el KNN del motor es fuerza bruta; honesto en r1) |
| `FtsScan(t)` | `0.2·N` (índice invertido perezoso del motor) |
| `Join INL` | `externas · (log2(N_interna)+1)` — válido si el lado interno es un scan sobre columna ordenable |
| `Join Hash` | `L+R` — válido si el lado build ≤ `hash_cap_rows` (65536 por defecto; el derrame a disco es B2, D7) |
| `Join Merge` | `L+R` — válido si ambos lados entregan filas ordenadas por su columna de join (PK o índice; el motor da ese orden gratis) |
| `TopK` | hijo + `hijo·log2(k+1)` |
| `Project` | hijo (proyección ~gratis) |

El planner es **glotón y determinista**: decide por nodo (orden de lados ×
estrategia), con desempate en prioridad `INL < Hash < Merge` (primero lo que
aprovecha índices) y el orden original de hijos antes que el swap. La
**enumeración exhaustiva** (`bestPlanCost`) explora el mismo espacio de
decisiones de forma global y alimenta el harness de aceptación: el costo
elegido debe quedar ≤ 2× el mejor enumerado (criterio literal de B7).

## 5. Verificación (banco fijo de 7 consultas, `gina-query`)

Ejecutado contra `b7-demo-data` (semilla determinista: 12 users con email,
age, bio FTS; 8 media con vec; 15 owns con `user_id`/`media_id` indexados).
Salida real de la sesión (EXIT 0):

| Consulta | Plan elegido | Costo | Ratio vs enumerado | Filas | Checksum (Wyhash, forma canónica) |
|---|---|---|---|---|---|
| Q1 punto sobre índice (`email eq`) | IndexScan | 5.6 | 1.00 | 1 | `0x388005132193dc29` |
| Q2 rango sobre índice (`age between`) | IndexScan | 9.6 | 1.00 | 5 | `0x275e0132ceb506c8` |
| Q3 híbrida insignia `KNN ⋈ owns ⋈ σ(age>21)(users)` | Hash + Hash | 71.2 | 1.00 | 8 | `0x19811b2bbae2d369` |
| Q4 `FTS(users.bio) ⋈ owns` | NestedLoop (sonda índice) | 29.2 | 1.00 | 8 | `0xd62aa8e70b825310` |
| Q5 `σ(email eq) ⋈ owns` | NestedLoop (sonda índice) | 25.5 | 1.00 | 1 | `0x057d399749bcac50` |
| Q6 predicado poco selectivo (`email ne`) | SeqScan + Filter | 12.0 | 1.00 | 11 | `0x7c78a2325f8b7f8a` |
| Q7 TopK sobre la híbrida | Hash + Hash + TopK | 72.2 | 1.00 | 3 | `0x459dc5c883ae205c` |

Criterios verificados en la sesión:

1. `zig build test` en verde (lector + 10 tests del planner; sin `libginadb`).
2. **≤2×**: ratio 1.00 en las 7 (elegido == mejor enumerado del espacio r1).
3. **EXPLAIN determinista**: dos corridas byte-iguales por consulta
   (verificado en tests, dentro del CLI y entre dos ejecuciones del demo).
4. **Diferencial**: filas del plan == filas de la composición fuerza bruta
   (checksums idénticos) en las 7. El diferencial compara *elecciones de
   plan* (pushdown del motor vs `gina_all`+filtro Zig; hash/merge/INL vs
   nested loop materializado), no las hojas: KNN/FTS son el mismo leaf en
   ambos caminos (los resultados del motor son el contrato, P1).
5. Regresiones Sesión 1: `gina-ffi-demo` y `gina-inspect` en verde sobre
   `demo-data` (rows:5, last_lsn:20, WAL íntegro).

## 6. Semántica de filas y determinismo

- Tras un join, la PK del stream es la del lado izquierdo; los campos se
  fusionan izquierda-gana y un campo derecho que colisiona se renombra a
  `r.<nombre>` (determinista y visible en `EXPLAIN`/resultados).
- `TopK` ordena por `(score desc, key asc)` cuando hay scores, si no por
  `key asc`.
- La forma canónica de checksum ordena filas por `(key, cuerpo)` y los
  campos por nombre; los números se imprimen con `{d}` (round-trip).
- El INL ejecuta una sonda de motor por fila externa
  (`select … where eq(join_col, valor)`); el número de llamadas FFI es
  el de filas externas (≤15 en el banco).

## 7. Límites conocidos de r1 (no bugs; decisiones registradas)

- **Corte de TopK con empates exactos**: si más de `k` filas empatan en
  `(score, key)` en el borde del corte, el conjunto elegido puede diferir
  entre estrategias (sort inestable). El banco lo evita; el caso general se
  cierra con un orden total documentado (r2, junto con D8).
- **Estimaciones toscas en datos diminutos** (Q3 estima 0.5 y devuelve 8):
  las heurísticas están pensadas para cardinalidades reales; el harness
  compara costos del modelo, no filas.
- **EXPLAIN del INL** muestra el nodo interno como fue planificado
  (`SeqScan owns`) y la estrategia explica la sonda; una anotación
  "probe target" es cosmética para r2.
- Merge join solo cuando ambos lados pueden entregarse ordenados por la
  columna de join (PK/índice); no hay merge con orden externo (D8).

## 8. Pendiente del bloque (registrado en NOTA-DE-ALCANCE)

D6 persistencia de estadísticas (histogramas/ndistinct, kernel Zig F2+);
D7 derrame a disco del hash join (B2); D8 re-asociación global de joins y
ordenes totales de TopK; D9 FK declarativas con integridad en escritura;
D10 composición con B5/B6 (pre/post-filtro KNN, Traverse) sobre este planner.
El port con Haskell (sesiones siguientes) consume la misma frontera pura
sin reabrir ninguna decisión de esta tabla.
