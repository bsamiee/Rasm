import { SqliteClient } from '@effect/sql-sqlite-do';
import { Config, Effect } from 'effect';
import { Engine } from '#/engine';
import { Sqlite } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteDoConfig = Omit<SqliteClient.SqliteClientConfig, 'db' | 'storage' | keyof Engine['Service']['names']> & {
    readonly storage: NonNullable<SqliteClient.SqliteClientConfig['storage']>;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = {
    layer: (config: SqliteDoConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, SqliteClient.make({ ...config, ...names }), Sqlite.dialect(names, { reserved: ['_cf_*'], streaming: true })),
    layerConfig: (config: Config.Wrap<SqliteDoConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(SqliteClient.SqliteClient, Config.unwrap(config).pipe(Effect.flatMap((settings) => SqliteClient.make({ ...settings, ...names }))), Sqlite.dialect(names, { reserved: ['_cf_*'], streaming: true })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
