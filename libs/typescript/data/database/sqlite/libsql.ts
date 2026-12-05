import { LibsqlClient } from '@effect/sql-libsql';
import { Config, Effect, Match } from 'effect';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type LibsqlFullConfig = Omit<LibsqlClient.LibsqlClientConfig.Full, 'intMode' | keyof Engine['Service']['names']>;
type LibsqlLiveConfig = Omit<LibsqlClient.LibsqlClientConfig.Live, keyof Engine['Service']['names']>;
type LibsqlConfig = LibsqlFullConfig | LibsqlLiveConfig;

// --- [CONSTANTS] -----------------------------------------------------------------------

const dialectOptions = { reserved: ['libsql_*', '_litestream_*'], batchAtomic: true } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Libsql = {
    layer: (config: LibsqlConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(LibsqlClient.LibsqlClient, LibsqlClient.make({ ...config, ...names }), sqliteDialect(names, dialectOptions)),
    layerConfig: (config: Config.Wrap<LibsqlFullConfig> | Config.Wrap<LibsqlLiveConfig> | Config.Config<LibsqlConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(
            LibsqlClient.LibsqlClient,
            Match.value(config).pipe(
                Match.when({ liveClient: Match.defined }, Config.unwrap<LibsqlLiveConfig>),
                Match.when({ url: Match.defined }, Config.unwrap<LibsqlFullConfig>),
                Match.orElse((direct) => direct),
                Effect.flatMap((settings) => LibsqlClient.make({ ...settings, ...names })),
            ),
            sqliteDialect(names, dialectOptions),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Libsql };
