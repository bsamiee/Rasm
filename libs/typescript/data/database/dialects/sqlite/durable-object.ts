import { SqliteClient } from '@effect/sql-sqlite-do';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDurableObject = SqlDialect.driver(SqliteClient.SqliteClient, SqliteClient.make, (client) => sqliteDialect(client, { reserved: ['_cf_*'], streaming: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDurableObject };
