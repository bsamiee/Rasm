import { SqliteClient } from '@effect/sql-sqlite-node';
import { openDatabaseFile } from '#/dialects/sqlite/database-file.node';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteNode = SqlDialect.driver(SqliteClient.SqliteClient, openDatabaseFile(SqliteClient.make), sqliteDialect);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
