import { LibsqlClient } from '@effect/sql-libsql';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Libsql = Engine.driver(LibsqlClient.LibsqlClient, LibsqlClient.make, (client) => sqliteDialect(client, { reserved: ['libsql_*', '_litestream_*'], batched: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libsql };
