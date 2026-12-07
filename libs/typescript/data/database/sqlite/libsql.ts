import { LibsqlClient } from '@effect/sql-libsql';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Libsql = Engine.driver(
    LibsqlClient.LibsqlClient,
    (config: LibsqlClient.LibsqlClientConfig) => LibsqlClient.make(config),
    (_, names) => sqliteDialect(names, { reserved: ['libsql_*', '_litestream_*'], batchAtomic: true }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libsql };
