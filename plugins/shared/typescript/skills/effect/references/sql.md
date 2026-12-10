# [SQL]

## [01]-[STATEMENTS]

Tagged templates return a `Statement`, an `Effect` of rows that also embeds in other templates. Values bind as parameters, and fragments splice SQL text:

```ts
import { Option } from 'effect';
import type { SqlClient } from 'effect/sql';

const page = (sql: SqlClient.SqlClient, { org, after }: { readonly org: string; readonly after: Option.Option<string> }) => {
    const matched = sql.and([sql`org = ${org}`, ...Option.toArray(Option.map(after, (id) => sql`id > ${id}`))]);
    return sql<{ id: string; name: string }>`SELECT id, name FROM item WHERE ${matched} ORDER BY id`;
};
```

`sql.and` compiles a lone clause without parentheses, and each kind of segment has its helper:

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

Compiled text and output:
- `sql.in` emits a placeholder per element, one statement per length, while a list bound once keeps one prepared text
- Empty `sql.and` and `sql.or` compile to `1=1`, so an empty `sql.or` matches every row, and empty `sql.csv` emits nothing
- Predicates that allow `NULL` on a non-null key force a scan, so their clause joins only for a nullable column
- PostgreSQL binds an array as one typed array, its elements sharing a type
- `.values` returns tuples, `.raw` driver metadata (`changes`, `lastInsertRowid` on `sqlite-node`), and `.unprepared` skips the statement cache
- `.compile(true)` returns text and parameters without name transforms, and `sql.withoutTransforms()` turns them off for catalog queries
- `.stream` runs on PostgreSQL and ClickHouse, and dies on `sqlite-node` and D1
- `SqlStream.asyncPauseResume` bridges a driver cursor with backpressure
- `sql.reactive(keys, query)` reruns a query as a `Stream` on invalidation, `sql.reactiveMailbox` as a scoped queue
- `SqlClient.SafeIntegers` set `true` decodes 64-bit integers of `sqlite-node` as `bigint`, which PostgreSQL `int8` does by itself

## [02]-[QUERIES_AND_MODELS]

`SqlSchema` encodes inputs with `Request`, passes encoded forms to `execute`, and decodes rows with `Result`:

| [INDEX] | [MEMBER]                  | [ROWS]                                                   |
| :-----: | :------------------------ | :------------------------------------------------------- |
|  [01]   | `SqlSchema.findAll`       | Any count                                                |
|  [02]   | `SqlSchema.findNonEmpty`  | At least one, failing `NoSuchElementError` on zero       |
|  [03]   | `SqlSchema.findOne`       | First row, ignoring extras, failing `NoSuchElementError` |
|  [04]   | `SqlSchema.findOneOption` | First row wrapped in `Option`                            |
|  [05]   | `SqlSchema.void`          | Zero rows read, omitting `Result` schema                 |

Finders are values that `Effect.fn` wraps, and `flow` keeps their error type through each handler:

```ts
import { Effect, Schema, flow } from 'effect';
import { SqlClient, SqlSchema } from 'effect/sql';

const Item = Schema.Struct({ id: Schema.String, name: Schema.NonEmptyString });

const insertItem = Effect.fn('Items.insert')(
    flow(
        SqlSchema.findOne({
            Request: Item,
            Result: Item,
            execute: (row) => SqlClient.SqlClient.use((sql) => sql`INSERT INTO item ${sql.insert(row).returning('*')}`),
        }),
        Effect.catchTag('NoSuchElementError', Effect.die),
    ),
);
```

- Queries that always emit a row (`INSERT … RETURNING`, `LEFT JOIN` over a literal row) turn `NoSuchElementError` into a defect
- `SqlSchema.void` runs a write without decoding its rows
- `Schema.fromJsonString(Schema.Array(Row))` in `Request` supplies JSON text to a list bound once
- `Schema.catchDecoding` on a stored JSON column keeps other rows readable when one document fails
- Filters, aggregates, and attributes of stored JSON run in SQL, a generated `VIRTUAL` column indexing an attribute
- `SqlModel.makeRepository(Model, { tableName, spanPrefix, idColumn, softDeleteColumn })` builds CRUD over the variants of a model class
- `SqlModel.makeResolvers` and `SqlResolver` (`ordered`, `grouped`, `findById`, `void`) batch concurrent calls within one transaction
- Batches outside a transaction run under their first caller's services, so callers with their own session settings open one

## [03]-[TRANSACTIONS_BATCHING_AND_MIGRATIONS]

`sql.withTransaction` runs an effect in a transaction and nested calls in savepoints, and `sql.batch(statements)` runs statements in order on one connection:
- PostgreSQL, libSQL, and D1 send a batch in one atomic round trip, and other drivers need `sql.withTransaction` around it for atomicity
- Transaction-local settings pair with their query in one batch (`SELECT set_config('app.org', ${org}, true)` before it)
- `sqlite-node` opens transactions with `BEGIN IMMEDIATE`, so reads inside one take the write lock, and `readonly: true` opens a reader
- `SqlClient.BeginTransaction` replaces `BEGIN` of a top-level transaction (`BEGIN ISOLATION LEVEL SERIALIZABLE`)
- Retries wrap the outermost `withTransaction` under `SqlError.isRetryable`, and a `ConnectionError` on `COMMIT` fails, its outcome unknown
- `sql.afterCommit(effect)` runs once the outermost commit succeeds, and a rollback or crash drops it
- `Reactivity.invalidate` inside a transaction waits for its commit
- Fibers that outlive a transaction fork under `Context.omit(sql.transactionService)`, as their statements fail once it ends
- Session advisory locks hold a reserved connection across transactions:

```ts
import { Array, Effect, Schedule } from 'effect';
import type { SqlClient, Statement } from 'effect/sql';

const exclusive = Effect.fnUntraced(function* <A, E, R>(sql: SqlClient.SqlClient, effect: Effect.Effect<A, E, R>) {
    const connection = yield* sql.reserve;
    const run = (statement: Statement.Statement<object>) => connection.executeUnprepared(...statement.compile(true), undefined);
    const lock = sql`SELECT 1 WHERE pg_try_advisory_lock(hashtextextended(current_schema(), 0))`;
    yield* Effect.acquireRelease(Effect.repeat(run(lock), { until: Array.isReadonlyArrayNonEmpty, schedule: Schedule.exponential('1 millis') }), () =>
        Effect.orDie(run(sql`SELECT pg_advisory_unlock(hashtextextended(current_schema(), 0))`)),
    );
    return yield* effect;
}, Effect.scoped);
```

Migrations run through `Migrator` and the migrator of each driver:
- `Migrator.make` runs each migration in a transaction, ClickHouse apart
- Loaders: `Migrator.fromRecord`, `fromGlob`, `fromBabelGlob`, and `MigratorFileSystem.fromFileSystem(dir)`
- `MigrationError` kinds: `BadState`, `ImportError`, `Failed`, `Duplicates`, `Locked`

## [04]-[DRIVERS]

Driver layers provide both their driver service and generic `SqlClient` with `Reactivity`; `layerConfig` reads `Config` values:

| [INDEX] | [PACKAGE]                 | [RUNTIME]       | [EXPORTS]                                      | [NOTES]                                 |
| :-----: | :------------------------ | :-------------- | :--------------------------------------------- | :-------------------------------------- |
|  [01]   | `@effect/sql-pg`          | Node, Bun, Deno | `PgClient`, `PgMigrator`, `PgPool`, `PgTypes`  | Pure Effect PostgreSQL, atomic `batch`  |
|  [02]   | `@effect/sql-pglite`      | Node, WASM      | `PgliteClient`, `PgliteMigrator`               | Embedded PostgreSQL                     |
|  [03]   | `@effect/sql-libsql`      | Node, Workers   | `LibsqlClient`, `LibsqlMigrator`               | Turso and libSQL client, atomic `batch` |
|  [04]   | `@effect/sql-d1`          | Workers         | `D1Client`                                     | Cloudflare D1 binding, atomic `batch`   |
|  [05]   | `@effect/sql-clickhouse`  | Node            | `ClickhouseClient`, `ClickhouseMigrator`       | HTTP client, `param`, `QueryId`         |
|  [06]   | `@effect/sql-mssql`       | Node            | `MssqlClient`, `MssqlMigrator`                 | Microsoft SQL Server                    |
|  [07]   | `@effect/sql-mysql2`      | Node            | `MysqlClient`, `MysqlMigrator`                 | MySQL and MariaDB                       |
|  [08]   | `@effect/sql-sqlite-node` | Node            | `SqliteClient`, `SqliteMigrator`               | Native `node:sqlite`, `backup`          |
|  [09]   | `@effect/sql-sqlite-bun`  | Bun             | `SqliteClient`, `SqliteMigrator`               | Built on `bun:sqlite`                   |
|  [10]   | `@effect/sql-sqlite-do`   | Workers         | `SqliteClient`, `SqliteMigrator`               | Durable Objects SQLite storage          |
|  [11]   | `@effect/sql-sqlite-wasm` | Browser, Worker | `SqliteClient`, `SqliteMigrator`, `OpfsWorker` | WASM SQLite with OPFS worker            |

Driver specifics:
- `sql.driver` names the driver (`pg`, `pglite`, `sqlite-node`), and `sql.onDialect` sends D1 to `sqlite`
- `SqliteClient` on Node serializes one connection in WAL mode, and waits on a write lock synchronously for `busyTimeout`, blocking the event loop
- `PgClient` reads `password` by an effect for each connection and takes `prepare: false` behind a transaction pooler
- `PgClient` with `multiplex: true` pipelines pooled queries, while transactions, streams, and `pg.listen(channel)` hold a connection
- `PgTypes.makeRegistry()` holds custom codecs by `register(oid, codec, { arrayOid })`, passed as `types`
- `pg.json(value)` binds `jsonb`, renaming keys by `transformQueryNames` unless `transformJson` is `false`
- `ClickhouseClient` reads `ClientMethod`, `QueryId`, and `ClickhouseSettings` for each statement from its context
