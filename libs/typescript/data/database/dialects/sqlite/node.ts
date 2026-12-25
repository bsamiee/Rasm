import { SqliteClient } from '@effect/sql-sqlite-node';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { openDatabaseFile } from '#/dialects/sqlite/open-database-file';
import { SqlDialect } from '#/sql-dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteNode = SqlDialect.driver(SqliteClient.SqliteClient, openDatabaseFile(SqliteClient.make), sqliteDialect);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
