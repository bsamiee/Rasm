import { SqliteClient } from '@effect/sql-sqlite-bun';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { openDatabaseFile } from '#/dialects/sqlite/open-database-file';
import { SqlDialect } from '#/sql-dialect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const make = openDatabaseFile((config: SqliteClient.SqliteClientConfig) => SqliteClient.make({ foreignKeys: true, ...config }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteBun = SqlDialect.driver(SqliteClient.SqliteClient, (config: Parameters<typeof make>[0]) => make({ ...config, filename: config.filename.trim() }), sqliteDialect);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteBun };
