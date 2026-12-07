# [EFFECT_SQL]

Database query execution, schema decoding, migrations, batching, and 11 cataloged SQL drivers over `effect/sql` 4.2.1.

## [01]-[CORE_MODULES]

`effect/sql` exports 9 barrel modules and subpath `effect/sql/MigratorFileSystem`:

| [INDEX] | [MODULE]             | [ROLE]                                                                                                |
| :-----: | :------------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | `SqlClient`          | Tagged template query service (`sql\`...\``, `insert`, `update`, `in`, `withTransaction`, `batch`)    |
|  [02]   | `Statement`          | Parameterized SQL helpers (`and`, `or`, `csv`, `CurrentTransformer`, `recordInsertHelper`)            |
|  [03]   | `SqlConnection`      | Low-level driver connection contract (`execute`, `executeRaw`, `executeStream`, `executeValues`)      |
|  [04]   | `SqlError`           | Tagged SQL error carrying cause and driver-mapped reasons                                             |
|  [05]   | `SqlSchema`          | Typed query wrappers (`findAll`, `findNonEmpty`, `findOne`, `findOneOption`) decoding via `Schema`    |
|  [06]   | `SqlModel`           | CRUD repository and resolver generators (`makeRepository`, `makeResolvers`) over `Model.Class`        |
|  [07]   | `SqlResolver`        | Batched `RequestResolver` helpers (`request`, `ordered`, `grouped`, `findById`) preventing N+1        |
|  [08]   | `SqlStream`          | Cursor-backed streaming query execution over `Stream`                                                 |
|  [09]   | `Migrator`           | Ordered schema migration runner (`make`, `fromGlob`, `fromBabelGlob`, `fromRecord`, `MigrationError`) |
|  [10]   | `MigratorFileSystem` | Filesystem migration loader (`effect/sql/MigratorFileSystem`) over `FileSystem`                       |

`SqlClient.batch` contract:
- Executes an array of statements under one tracing span on the active transaction (empty batch returns `[]` without acquiring)
- Applies `Statement.CurrentTransformer` and client compilation to every statement in the batch
- PostgreSQL (`@effect/sql-pg`) and libSQL (`@effect/sql-libsql`) send batches in one round trip and one transaction outside `withTransaction`
- Other drivers execute batched statements sequentially; wrap in `sql.withTransaction` when atomicity is required
- Suits per-query transaction-local setup (`SELECT set_config('app.organization_id', ${org}, true)` followed by `SELECT * FROM item`)

## [02]-[DRIVER_MATRIX]

Eleven `@effect/sql-*@4.2.1` packages and `@effect/wa-sqlite@0.2.1` sit in `pnpm-workspace.yaml`:

| [INDEX] | [PACKAGE]                 | [RUNTIME]       | [EXPORTS]                                | [NOTES]                                      |
| :-----: | :------------------------ | :-------------- | :--------------------------------------- | :------------------------------------------- |
|  [01]   | `@effect/sql-pg`          | Node, Bun, Deno | `PgClient`, `PgMigrator`, `PgPool`       | Pure Effect PG wire protocol, 1-RTT `batch`  |
|  [02]   | `@effect/sql-pglite`      | Node, WASM      | `PgliteClient`, `PgliteMigrator`         | Embedded PostgreSQL (`@electric-sql/pglite`) |
|  [03]   | `@effect/sql-libsql`      | Node, Workers   | `LibsqlClient`, `LibsqlMigrator`         | Turso and libSQL client, 1-RTT `batch`       |
|  [04]   | `@effect/sql-d1`          | Workers         | `D1Client`                               | Cloudflare D1 binding adapter                |
|  [05]   | `@effect/sql-clickhouse`  | Node            | `ClickhouseClient`, `ClickhouseMigrator` | ClickHouse HTTP client (`platform-node`)     |
|  [06]   | `@effect/sql-mssql`       | Node            | `MssqlClient`, `MssqlMigrator`           | Microsoft SQL Server driver                  |
|  [07]   | `@effect/sql-mysql2`      | Node            | `MysqlClient`, `MysqlMigrator`           | MySQL and MariaDB driver over `mysql2`       |
|  [08]   | `@effect/sql-sqlite-node` | Node 27         | `SqliteClient`, `SqliteMigrator`         | Native `node:sqlite` (`DatabaseSync`)        |
|  [09]   | `@effect/sql-sqlite-bun`  | Bun             | `SqliteClient`, `SqliteMigrator`         | Built on `bun:sqlite`                        |
|  [10]   | `@effect/sql-sqlite-do`   | Cloudflare DO   | `SqliteClient`, `SqliteMigrator`         | Cloudflare Durable Objects SQLite storage    |
|  [11]   | `@effect/sql-sqlite-wasm` | Browser, Worker | `SqliteClient`, `OpfsWorker`             | WASM SQLite (`@effect/wa-sqlite@0.2.1`)      |

Driver operational notes:
- `@effect/sql-sqlite-node` uses native `node:sqlite` (`DatabaseSync`, `backup`); synchronous busy waits block the Node event loop
- `@effect/sql-sqlite-wasm` runs on `@effect/wa-sqlite@0.2.1` (`peerDependencyRules` widens `^0.2.1`) and adds `OpfsWorker` for OPFS
- `@effect/sql-pglite` overrides `@electric-sql/pglite` to `catalog:` so PL/pgSQL and contrib extensions share one build
