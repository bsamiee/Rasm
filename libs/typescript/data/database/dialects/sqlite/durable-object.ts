import { SqliteClient } from '@effect/sql-sqlite-do';
import { Engine } from '#/dialects/engine';
import { sqliteDialect } from '#/dialects/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = Engine.driver(SqliteClient.SqliteClient, SqliteClient.make, (client) => sqliteDialect(client, { reserved: ['_cf_*'], streaming: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
