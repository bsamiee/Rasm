import { LibsqlClient } from '@effect/sql-libsql';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Libsql = Engine.driver(LibsqlClient.LibsqlClient, LibsqlClient.make, (client) => sqliteDialect(client, { reserved: ['libsql_*', '_litestream_*'], batched: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libsql };
