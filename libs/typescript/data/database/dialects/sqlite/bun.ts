import { SqliteClient } from '@effect/sql-sqlite-bun';
import { openDatabaseFile } from '#/dialects/sqlite/database-file.node';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const make = openDatabaseFile((config: SqliteClient.SqliteClientConfig) => SqliteClient.make({ foreignKeys: true, ...config }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteBun = SqlDialect.driver(SqliteClient.SqliteClient, (config: Parameters<typeof make>[0]) => make({ ...config, filename: config.filename.trim() }), sqliteDialect);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteBun };
