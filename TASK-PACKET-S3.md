# TASK-PACKET — Sesión 3: B7 «Relaciones, joins y optimización» (planner), release r1

**Comisión del usuario (literal):** «Sesión 3 como release para (B7 planner) +
actualización de documentación, README y cambios que han sido aplicados».

**Autoridad de diseño:** `docs/GINADB-BLOQUES-MULTIMODELO.md` §B7 y §1.2
(contrato de bloque); `docs/GINADB-PRINCIPIOS-DISENO.md` P1/P8/P11;
skill `immutable-db-scope-guard`.

---

## Objetivo

Primera iteración **madura y verificable** del bloque B7: un planner por
costos puro en Zig 0.17.1 que compone consultas híbridas sobre la C ABI
congelada del motor C++ 0.7 (oráculo), con `EXPLAIN` determinista, ejecutor
de composición y banco de consultas fijo con verificación diferencial. La
sesión termina en **release** (tag + ZIP con `.git`).

## In-scope (archivos que se pueden tocar)

| Archivo | Cambio |
|---|---|
| `zig/planner.zig` | **Nuevo.** Núcleo B7-r1: algebra lógica, estadísticas, selectividad, modelo de costos, planner determinista, `EXPLAIN`, ejecutor puro con hojas por callback. Tests unitarios incluidos. |
| `zig/query.zig` | **Nuevo.** CLI `gina-query`: siembra `b7-demo-data` vía C ABI, construye estadísticas vivas (`gina_count`/`gina_schema`), corre el banco fijo: `EXPLAIN` + ejecución + diferencial contra fuerza bruta + checksums + auto-verificación de determinismo. |
| `zig/build.zig` | Cablear módulo planner, binario `gina-query` (paso `query`) y tests del planner dentro del paso `test`. |
| `.gitignore` | Añadir `/b7-demo-data/` (directorio de datos generado por el CLI). |
| `docs/B7-PLANNER.md` | **Nuevo.** Contrato §1.2 de B7 lleno para r1: modelo, keys, WAL, operadores, estadísticas, mantenimiento, formato, pruebas. |
| `README.md` | Actualizar: herramientas Zig 0.17, planner/EXPLAIN, estado de bloques. |
| `REGISTRO-DE-CAMBIOS.md` | Entrada 2 (append-only) con los cambios aplicados. |
| `NOTA-DE-ALCANCE.md` | Sección Sesión 3 (supuestos y desviaciones). |
| `TASK-PACKET-S3.md` | Este documento. |

## Out-of-scope (prohibido en esta sesión)

- **Cualquier cambio en el motor C++** (`src/`, `include/`, `tools/`,
  `tests/`, `benchmark/`, `examples/`, `Makefile`, `CMakeLists.txt`):
  el 0.7 sigue congelado como oráculo.
- **Port con Haskell (FFI)**: reservado para sesiones posteriores; solo se
  mantiene la frontera de diseño (planner = funciones puras; I/O solo en el
  borde) para que el puerto futuro no reabra decisiones.
- **Kernel de almacenamiento en Zig (F2–F5)** y todo lo que lo requiere:
  histogramas persistidos, mantenimiento incremental de estadísticas,
  derrame a disco del hash join (B2), kinds nuevos de WAL, `space_kind`.
- **FK con integridad referencial en la ruta de escritura** (solo queda como
  posible hint del planner, no implementado).
- **Re-asociación completa de árboles de joins** (r1 decide orden lado a lado
  y estrategia por nodo; la enumeración global de órdenes queda para r2).
- Nuevos bloques (B1–B12 distintos de B7), B11, cambios de formato.

## Criterios de verificación (acordados con el documento de bloques)

1. **`zig build test` en verde** (lector + planner; sin depender de
   `libginadb.so`).
2. **Aceptación B7 textual** («plan elegido ≤ 2× el mejor plan manual en un
   banco de consultas fijo; `EXPLAIN` determinista»):
   - harness en tests + CLI: costo del plan elegido ≤ 2× mejor costo
     enumerado sobre el espacio de decisiones de r1, en el banco fijo;
   - `EXPLAIN` determinista byte a byte (dos corridas iguales; verificado
     en test y en el CLI).
3. **Corrección diferencial de composición**: los resultados del plan
   elegido == resultados de la composición fuerza bruta (scans completos +
   nested loop + filtros en Zig), con checksum Wyhash sobre la forma
   canónica; el CLI termina EXIT 0 solo si todo coincide.
4. **Regresiones de la Sesión 1 intactas**: `gina-ffi-demo` y `gina-inspect`
   siguen funcionando sobre `demo-data`.
5. **Gobernanza**: commits atómicos en inglés, Entrada 2 append-only en el
   registro, tag de release anotado, ZIP con `.git` completo en `download/`.

## Contrato §1.2 de B7-r1 (resumen; versión completa en `docs/B7-PLANNER.md`)

| Ítem | Declaración r1 |
|---|---|
| Modelo | Streams de filas `(pk, campos, score?)`; un solo algebra para todos los modelos (§3 del doc de bloques) |
| Keyspaces | Ninguno nuevo; capa de solo lectura sobre la C ABI |
| WAL | Ningún kind nuevo; no hay estructuras persistidas del planner |
| Operadores | Scan, IndexScan, Filter, Project, Join(INL/Hash/Merge), TopK, KNN, FTS |
| Estadísticas | Cardinalidad viva (`gina_count`) + presencia de índice/FTS (`gina_schema`) + selectividades heurísticas documentadas |
| Mantenimiento | Ninguno (sin estado persistido); rebuild al abrir |
| Formato | Planes en memoria; `EXPLAIN` es texto; nada persistido (P1/P11 intactos) |
| Pruebas | Unitarias puras + aceptación ≤2× + determinismo EXPLAIN + diferencial E2E con checksum |

## Puerto con Haskell (no ejecutar; solo tener en cuenta)

El planner r1 respeta la frontera decidida: **estadísticas → función pura →
plan**, y **evento/hoja → I/O → fila**. Cuando el port exista, el algebra y
el modelo de costos se pueden consumir como eventos tipados sin reabrir
decisiones de diseño.
