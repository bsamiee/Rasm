import { SqliteClient } from '@effect/sql-sqlite-do';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = Engine.driver(SqliteClient.SqliteClient, SqliteClient.make, (client) => sqliteDialect(client, { reserved: ['_cf_*'], streaming: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
