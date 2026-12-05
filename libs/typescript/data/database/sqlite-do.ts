import { SqliteClient } from '@effect/sql-sqlite-do';
import type { Config } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteDoConfig = Omit<SqliteClient.SqliteClientConfig, 'db' | 'storage' | keyof Engine['Service']['names']> & {
    readonly storage: NonNullable<SqliteClient.SqliteClientConfig['storage']>;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = {
    layer: (config: SqliteDoConfig, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(SqliteClient.SqliteClient, SqliteClient.make({ ...config, ...names }), sqliteDialect(names, { reserved: ['_cf_*'], streaming: true })),
    layerConfig: (config: Config.Wrap<SqliteDoConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => SqliteClient.make({ ...settings, ...names }), sqliteDialect(names, { reserved: ['_cf_*'], streaming: true })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
