import { SqliteClient } from '@effect/sql-sqlite-wasm';
import { Effect, flow } from 'effect';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const enforceForeignKeys = <A extends SqliteClient.SqliteClient, E, R>(opened: Effect.Effect<A, E, R>) => Effect.tap(opened, (client) => client`PRAGMA foreign_keys = ON`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteWasm = {
    ...SqlDialect.driver(SqliteClient.SqliteClient, flow(SqliteClient.make, enforceForeignKeys), (client) => sqliteDialect(client, { fulltext: false })),
    layerMemory: SqlDialect.driver(SqliteClient.SqliteClient, flow(SqliteClient.makeMemory, enforceForeignKeys), (client) => sqliteDialect(client, { streaming: true, fulltext: false })).layer,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteWasm };
