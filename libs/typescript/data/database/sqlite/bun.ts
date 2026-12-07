import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-bun';
import { Boolean, type Config, Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteBunConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']> & {
    readonly extensions?: readonly string[] | undefined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const acquire = ({ extensions, ...config }: SqliteBunConfig, names: Engine['Service']['names']) => {
    const client = SqliteClient.make({ ...config, ...names }).pipe(
        Effect.tap((opened) => opened`PRAGMA foreign_keys = ON`),
        Effect.tap((opened) => Effect.forEach(extensions ?? [], opened.loadExtension, { discard: true })),
    );
    const target = config.filename.trim();
    const skipDir = target === '' || target === ':memory:' || target.startsWith('file:') || config.readonly === true || config.readwrite === false || config.create === false;
    return Boolean.match(skipDir, {
        onTrue: () => client,
        onFalse: () => {
            const folder = dirname(target);
            return FileSystem.FileSystem.use((files) => files.makeDirectory(folder, { recursive: true })).pipe(
                Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create directory ${folder}`, operation: 'connect' }) })),
                Effect.andThen(client),
            );
        },
    });
};
const dialect =
    (names: Engine['Service']['names']) =>
    ({ config: { filename, readonly, readwrite } }: SqliteClient.SqliteClient) => {
        const target = filename.trim();
        return Boolean.match(readonly === true || readwrite === false || target === '' || target === ':memory:', {
            onTrue: () => sqliteDialect(names),
            onFalse: () => {
                const url = target.startsWith('file:') ? URL.parse(target) : undefined;
                return sqliteDialect(names, {
                    open:
                        url === undefined ||
                        (url !== null && url.pathname !== '/' && url.pathname !== '/:memory:' && url.searchParams.get('mode') !== 'ro' && url.searchParams.get('mode') !== 'memory' && url.searchParams.get('vfs') !== 'memdb' && !/^(?:[1-9]|true$|yes$|on$)/iu.test(url.searchParams.get('immutable') ?? '')),
                });
            },
        });
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteBun = {
    layer: (config: SqliteBunConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, acquire(config, names), dialect(names)),
    layerConfig: (config: Config.Wrap<SqliteBunConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => acquire(settings, names), dialect(names)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteBun };
