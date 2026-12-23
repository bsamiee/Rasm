import { SqliteClient } from '@effect/sql-sqlite-wasm';
import { Effect, flow } from 'effect';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [OPERATIONS] ----------------------------------------------------------------------

const foreignKeys = <A extends SqliteClient.SqliteClient, E, R>(opened: Effect.Effect<A, E, R>) => Effect.tap(opened, (client) => client`PRAGMA foreign_keys = ON`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    ...Engine.driver(SqliteClient.SqliteClient, flow(SqliteClient.make, foreignKeys), (client) => sqliteDialect(client, { fulltext: false })),
    memory: Engine.driver(SqliteClient.SqliteClient, flow(SqliteClient.makeMemory, foreignKeys), (client) => sqliteDialect(client, { streaming: true, fulltext: false })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
