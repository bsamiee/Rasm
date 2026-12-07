import { SqliteClient } from '@effect/sql-sqlite-wasm';
import { Effect } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    ...Engine.driver(
        SqliteClient.SqliteClient,
        (config: SqliteClient.SqliteClientConfig) => SqliteClient.make(config).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`)),
        (_, names) => sqliteDialect(names, { fulltext: false }),
    ),
    memory: Engine.driver(
        SqliteClient.SqliteClient,
        (config: SqliteClient.SqliteClientMemoryConfig) => SqliteClient.makeMemory(config).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`)),
        (_, names) => sqliteDialect(names, { streaming: true, fulltext: false }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
