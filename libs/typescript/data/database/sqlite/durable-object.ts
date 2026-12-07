import { SqliteClient } from '@effect/sql-sqlite-do';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = Engine.driver(SqliteClient.SqliteClient, SqliteClient.make, (_, names) => sqliteDialect(names, { reserved: ['_cf_*'], streaming: true }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
