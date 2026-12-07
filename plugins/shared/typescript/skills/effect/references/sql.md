# [SQL]

## [01]-[STATEMENTS]

Tagged templates `` sql`...` `` return a `Statement<A>` acting as both an `Effect` of rows and a composable fragment. Interpolated values bind as parameters, arrays included, while fragments and helpers splice SQL text. Conditional clauses join via spread to compile lone predicates without parentheses and preserve index use:

```ts
const matched = sql.or([
    sql`${column} IN (SELECT e.value FROM json_each(${body}) e)`,
    ...(nullable ? [sql`(${column} IS NULL AND EXISTS (SELECT 1 FROM json_each(${body}) e WHERE e.value IS NULL))`] : []),
]);
```

`body` holds JSON text of requested values, and adding an `IS NULL` branch on a non-null key forces a scan. Segment kind selects the helper:

| [INDEX] | [SEGMENT]               | [HELPER]                                                                                          |
| :-----: | :---------------------- | :------------------------------------------------------------------------------------------------ |
|  [01]   | Identifier              | `sql(name)`, applying `transformQueryNames` then splitting on dots                                |
|  [02]   | Raw SQL text            | `sql.literal(text)`                                                                               |
|  [03]   | Raw SQL with parameters | `sql.unsafe(text, params)`                                                                        |
|  [04]   | List bound once         | JSON text via `json_each(${text})` on SQLite, `= any(${list})` on PostgreSQL                      |
|  [05]   | List bound per element  | `sql.in(column, values)`, compiling empty lists to `1=0`                                          |
|  [06]   | Row inserts or updates  | `sql.insert(rows).returning('*')`, `sql.update(row, omit)`                                        |
|  [07]   | Bulk updates by key     | `sql.updateValues(rows, alias)`, rejected on SQLite and D1                                        |
|  [08]   | Joined clauses          | `sql.and`, `sql.or`, `sql.csv`, `sql.join(separator, parentheses, fallback)`                      |
|  [09]   | Dialect branch          | `sql.onDialect({ pg, sqlite, mysql, mssql, clickhouse })`, `onDialectOrElse({ orElse, ...arms })` |
|  [10]   | Standalone fragment     | `Statement.fragment([Statement.parameter(value)])`, `Statement.identifier`, `Statement.csv`       |

Helper compilation and output rules:
- `sql.in` emits one placeholder per element, preparing distinct statements per length, while single-bind lists keep one statement text
- `sql.and` and `sql.or` compile empty lists to `1=1`, matching every row on empty `sql.or`, while empty `sql.csv` emits nothing
- PostgreSQL binds arrays as typed arrays sharing one inferred element type
- Push filtering and derivations (`substr`, `instr`, `MAX(...) FILTER (WHERE ...)`) into SQL in place of post-processing rows in memory
- `.values` returns positional tuples, `.raw` returns driver metadata (`{ changes, lastInsertRowid }` on `sqlite-node`), `.unprepared` skips caches
- `.compile(true)` returns SQL text and parameters without name transforms; `sql.withoutTransforms()` disables transforms for catalog queries
- `.stream` streams rows on PostgreSQL and ClickHouse, dying on `sqlite-node` and D1
- `SqlStream.asyncPauseResume(register, bufferSize)` bridges callback cursors with backpressure `onPause` and `onResume` hooks
- `sql.reactive(keys, query)` reruns queries as a `Stream` on invalidation; `sql.reactiveMailbox` exposes a scoped queue
- `Effect.provideService(SqlClient.SafeIntegers, true)` decodes 64-bit integers as `bigint` on `sqlite-node`; PostgreSQL `int8` defaults to `bigint`

## [02]-[QUERIES_AND_MODELS]

`SqlSchema` encodes inputs with `Request`, passes encoded forms to `execute`, and decodes rows with `Result`:

| [INDEX] | [MEMBER]                  | [ROWS]                                                   |
| :-----: | :------------------------ | :------------------------------------------------------- |
|  [01]   | `SqlSchema.findAll`       | Any count                                                |
|  [02]   | `SqlSchema.findNonEmpty`  | At least one, failing `NoSuchElementError` on zero       |
|  [03]   | `SqlSchema.findOne`       | First row, ignoring extras, failing `NoSuchElementError` |
|  [04]   | `SqlSchema.findOneOption` | First row wrapped in `Option`                            |
|  [05]   | `SqlSchema.void`          | Zero rows read, omitting `Result` schema                 |

Construct finders once at module scope and compose trailing error transforms through `Function.flow` inside `Effect.fn` to preserve error inference:

```ts
const readDocument = Effect.fn('readDocument')(
    Function.flow(
        SqlSchema.findOne({
            Request: DocumentKey,
            Result: Draft,
            execute: (key) => SqlClient.SqlClient.use((sql) => sql`SELECT COALESCE(d.revision, 0) AS revision, COALESCE(d.body, ${initial}) AS data FROM (SELECT ${key} AS key) k LEFT JOIN documents d ON d.key = k.key`),
        }),
        Effect.catchTag('NoSuchElementError', Effect.die),
        Effect.catchTag(['SqlError', 'SchemaError'], unavailable),
    ),
);
```

`DocumentKey` is the request schema, `Draft` the row schema, `initial` the encoded empty document, and `unavailable` maps failures to `ServiceUnavailable`. Query and model rules:
- Queries guaranteed to emit a row (`LEFT JOIN` over a literal row, `INSERT ... RETURNING`) promote `NoSuchElementError` via `Effect.die`
- Name only needed columns in `RETURNING`; run discarded writes through `SqlSchema.void` to skip row decoding
- `Schema.fromJsonString(Schema.Array(Row))` in request schemas supplies JSON text for single-bind list queries
- Wrap stored JSON columns in `Schema.catchDecoding` inside `SqlSchema` results, keeping sibling rows readable when one document fails decode
- Derive indexed attributes from stored JSON via generated `VIRTUAL` columns in place of duplicating written columns
- `SqlModel.makeRepository(Model, { tableName, spanPrefix, idColumn, softDeleteColumn })` builds CRUD methods over `Model.Class`
- `SqlModel.makeResolvers(Model, options)` generates batched `RequestResolver` instances for `insert`, `insertVoid`, `findById`, and `delete`
- `SqlResolver` (`ordered`, `grouped`, `findById`, `void`) batches concurrent calls keyed by active transaction under the first caller's services
- Outside a transaction, callers holding different session settings share a `SqlResolver` batch

## [03]-[TRANSACTIONS_BATCHING_AND_MIGRATIONS]

`sql.withTransaction` executes effects in a transaction and nested calls in savepoints; `sql.batch(statements)` executes statements in order on one connection under one span, returning rows typed per statement:
- Empty `sql.batch([])` returns `[]` without acquiring a connection; `Statement.CurrentTransformer` applies to every statement in a batch
- PostgreSQL and libSQL send `sql.batch` in one round trip and one transaction outside `withTransaction`
- Other drivers run `sql.batch` statements sequentially; wrap in `sql.withTransaction` when atomicity is required
- Pair transaction-local setup with a query in `sql.batch` (`SELECT set_config('app.org', ${org}, true)` followed by `SELECT * FROM item`)
- `sqlite-node` starts writable transactions with `BEGIN IMMEDIATE` (taking the write lock for reads); read-only stores open with `readonly: true`
- `SqlClient.BeginTransaction` overrides `BEGIN` for top-level transactions (`BEGIN ISOLATION LEVEL SERIALIZABLE`)
- `SqlError` reasons include `UniqueViolation`, `ConstraintError`, `DeadlockError`, `SerializationError`, and `LockTimeoutError` (`isRetryable`)
- Wrap retries around the outermost `withTransaction` to rerun the full body and `COMMIT`; never retry `ConnectionError` on `COMMIT`
- `sql.afterCommit(effect)` runs uninterruptibly once the outermost commit succeeds, discards callbacks on rollback, and loses them on crash
- `Reactivity.invalidate` defers to commit when reading the transaction's `Reactivity` service
- Fibers outliving their transaction fail statements; fork outside work with `Context.omit(sql.transactionService)`
- Session advisory locks span transactions on a reserved `sql.reserve` connection through `connection.executeUnprepared`, avoiding long snapshots:

```ts
const exclusive = <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) =>
    Effect.scoped(
        Effect.flatMap(sql.reserve, (connection) => {
            const run = (statement: Statement.Statement<object>) => connection.executeUnprepared(...statement.compile(true), undefined);
            const lock = sql`SELECT 1 WHERE pg_try_advisory_lock(hashtextextended(current_schema(), 0))`;
            const held = Effect.acquireRelease(Effect.repeat(run(lock), { until: Array.isReadonlyArrayNonEmpty, schedule: Schedule.exponential(Duration.millis(1)) }), () =>
                Effect.orDie(run(sql`SELECT pg_advisory_unlock(hashtextextended(current_schema(), 0))`)),
            );
            return Effect.andThen(held, effect);
        }),
    );
```

Migrations run through `Migrator` (`effect/sql`) and driver migrators (`PgMigrator`, `SqliteMigrator`, `ClickhouseMigrator`):
- `Migrator.make({ transformWrites, dumpSchema })` runs pending migrations in a transaction (untransactional on ClickHouse) under `Migrator.run`
- Loaders include `Migrator.fromRecord`, `Migrator.fromGlob`, `Migrator.fromBabelGlob`, and `effect/sql/MigratorFileSystem` over `FileSystem`
- `MigrationError` classifies failures by `kind`: `BadState`, `ImportError`, `Failed`, `Duplicates`, or `Locked`

## [04]-[DRIVERS]

Driver layers provide both their driver service and generic `SqlClient` with `Reactivity`; `layerConfig` reads `Config` values:

| [INDEX] | [PACKAGE]                 | [RUNTIME]          | [EXPORTS]                                | [NOTES]                                      |
| :-----: | :------------------------ | :----------------- | :--------------------------------------- | :------------------------------------------- |
|  [01]   | `@effect/sql-pg`          | Node, Bun, Deno    | `PgClient`, `PgMigrator`, `PgPool`       | Pure Effect PostgreSQL wire, atomic `batch`  |
|  [02]   | `@effect/sql-pglite`      | Node, WASM         | `PgliteClient`, `PgliteMigrator`         | Embedded PostgreSQL                          |
|  [03]   | `@effect/sql-libsql`      | Node, Workers      | `LibsqlClient`, `LibsqlMigrator`         | Turso and libSQL client, atomic `batch`      |
|  [04]   | `@effect/sql-d1`          | Workers            | `D1Client`                               | Cloudflare D1 binding, `batch` atomic        |
|  [05]   | `@effect/sql-clickhouse`  | Node               | `ClickhouseClient`, `ClickhouseMigrator` | HTTP client, `param`, `asCommand`, `QueryId` |
|  [06]   | `@effect/sql-mssql`       | Node               | `MssqlClient`, `MssqlMigrator`           | Microsoft SQL Server                         |
|  [07]   | `@effect/sql-mysql2`      | Node               | `MysqlClient`, `MysqlMigrator`           | MySQL and MariaDB                            |
|  [08]   | `@effect/sql-sqlite-node` | Node               | `SqliteClient`, `SqliteMigrator`         | Native `node:sqlite`, `backup`               |
|  [09]   | `@effect/sql-sqlite-bun`  | Bun                | `SqliteClient`, `SqliteMigrator`         | Built on `bun:sqlite`                        |
|  [10]   | `@effect/sql-sqlite-do`   | Cloudflare Workers | `SqliteClient`, `SqliteMigrator`         | Durable Objects SQLite storage               |
|  [11]   | `@effect/sql-sqlite-wasm` | Browser, Worker    | `SqliteClient`, `OpfsWorker`             | WASM SQLite with OPFS worker                 |

Driver specifics:
- `sql.driver` identifies drivers without the `@effect/sql-` prefix (`pg`, `pglite`, `sqlite-node`); `sql.onDialect` routes D1 to `sqlite`
- `SqliteClient` on Node serializes one `node:sqlite` connection, turns on WAL unless `disableWAL` or `readonly`, and caches 200 statements
- `SqliteClient` `busyTimeout` (5 seconds) waits synchronously on write locks, blocking the Node event loop
- `PgClient` pools via `minConnections`, `maxConnections` (10), `idleTimeout` (60 seconds), `connectionTTL`, and `acquireTimeout`
- `PgClient` reads `password` effectfully per connection, takes `prepare: false` behind transaction poolers, and sets session `startupParameters`
- `PgClient` `multiplex: true` pipelines pooled queries while transactions, streams, and `pg.listen(channel)` reserve dedicated connections
- Register custom PostgreSQL codecs on `PgTypes.makeRegistry().register(oid, { decode, encode }, { arrayOid })` returning `Result`, passed via `types`
- `pg.json(value)` binds `jsonb` transforming keys via `transformQueryNames` unless `transformJson: false`
- `ClickhouseClient` reads `ClientMethod`, `QueryId`, and `ClickhouseSettings` per statement via `Effect.updateService`
