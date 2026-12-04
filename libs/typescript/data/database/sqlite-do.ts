import { SqliteClient } from '@effect/sql-sqlite-do';
import { Config, Effect, Struct } from 'effect';
import { Engine } from '#/engine';
import { Sqlite } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteDoConfig = Omit<SqliteClient.SqliteClientConfig, 'db' | 'storage' | keyof Engine['Service']['names']> & {
    readonly storage: NonNullable<SqliteClient.SqliteClientConfig['storage']>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialect = (names: Engine['Service']['names']): Engine['Service'] => ({
    ...Struct.omit(Sqlite, ['open']),
    names,
    plan: Sqlite.plan(['_cf_*']),
    rows: { ...Sqlite.rows, streaming: true },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteDo = {
    layer: (config: SqliteDoConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, SqliteClient.make({ ...config, ...names }), () => dialect(names)),
    layerConfig: (config: Config.Wrap<SqliteDoConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, Config.unwrap(config).pipe(Effect.flatMap((settings) => SqliteClient.make({ ...settings, ...names }))), () => dialect(names)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteDo };
