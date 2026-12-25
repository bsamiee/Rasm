import { SqliteClient } from '@effect/sql-sqlite-do';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDurableObject = SqlDialect.driver(
    SqliteClient.SqliteClient,
    (config: SqliteClient.SqliteClientConfig & { readonly storage: NonNullable<SqliteClient.SqliteClientConfig['storage']> }) => SqliteClient.make(config),
    (client) => sqliteDialect(client, { reserved: ['_cf_*'], streaming: true }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDurableObject };
