import { SqliteClient } from '@effect/sql-sqlite-do';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = Engine.driver(SqliteClient.SqliteClient, SqliteClient.make, (client) => sqliteDialect(client, { reserved: ['_cf_*'], streaming: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
