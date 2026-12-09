import { SqliteClient } from '@effect/sql-sqlite-wasm';
import { Effect } from 'effect';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    ...Engine.driver(
        SqliteClient.SqliteClient,
        (config: SqliteClient.SqliteClientConfig) => SqliteClient.make(config).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`)),
        (client) => sqliteDialect(client, { fulltext: false }),
    ),
    memory: Engine.driver(
        SqliteClient.SqliteClient,
        (config: SqliteClient.SqliteClientMemoryConfig) => SqliteClient.makeMemory(config).pipe(Effect.tap((client) => client`PRAGMA foreign_keys = ON`)),
        (client) => sqliteDialect(client, { streaming: true, fulltext: false }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
