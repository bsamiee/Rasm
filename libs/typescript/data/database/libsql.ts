import { LibsqlClient } from '@effect/sql-libsql';
import type { Config } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type StripNames<T> = T extends unknown ? Omit<T, keyof Engine['Service']['names']> : never;
type LibsqlConfig = StripNames<LibsqlClient.LibsqlClientConfig>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Libsql = {
    layer: (config: LibsqlConfig, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(LibsqlClient.LibsqlClient, LibsqlClient.make({ ...config, ...names }), sqliteDialect(names, { reserved: ['libsql_*', '_litestream_*'], transactional: true, batchAtomic: true })),
    layerConfig: (config: Config.Wrap<LibsqlConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(LibsqlClient.LibsqlClient, config, (settings) => LibsqlClient.make({ ...settings, ...names }), sqliteDialect(names, { reserved: ['libsql_*', '_litestream_*'], transactional: true, batchAtomic: true })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libsql };
