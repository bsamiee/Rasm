import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-node';
import { Boolean, type Config, Effect, FileSystem, Option } from 'effect';
import { SqlError } from 'effect/sql';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteNodeConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']> & { readonly extensions?: readonly string[] | undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const uriTrue = /^(?:[1-9]|true$|yes$|on$)/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const acquire = Effect.fnUntraced(function* ({ extensions, ...config }: SqliteNodeConfig, names: Engine['Service']['names']) {
    const needsDir = config.readonly !== true && config.filename !== ':memory:' && config.filename !== '' && !config.filename.startsWith('file:');
    yield* Boolean.match(needsDir, {
        onFalse: () => Effect.void,
        onTrue: () => {
            const folder = dirname(config.filename);
            return FileSystem.FileSystem.use((files) => files.makeDirectory(folder, { recursive: true })).pipe(Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create directory ${folder}`, operation: 'connect' }) })));
        },
    });
    const client = yield* SqliteClient.make({ ...config, ...names });
    yield* Option.fromUndefinedOr(extensions).pipe(
        Option.match({
            onNone: () => Effect.void,
            onSome: (list) => Effect.forEach(list, client.loadExtension, { discard: true }),
        }),
    );
    return client;
});
const dialect =
    (names: Engine['Service']['names']) =>
    ({ config: { filename, readonly } }: SqliteClient.SqliteClient) => {
        const uri = filename.startsWith('file:') ? URL.parse(filename) : undefined;
        const mode = uri?.searchParams.get('mode');
        const open =
            readonly !== true && filename !== ':memory:' && filename !== '' && (uri === undefined || (uri !== null && uri.pathname !== '/' && uri.pathname !== '/:memory:' && mode !== 'ro' && mode !== 'memory' && uri.searchParams.get('vfs') !== 'memdb' && !uriTrue.test(uri.searchParams.get('immutable') ?? '')));
        return sqliteDialect(names, { open });
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteNode = {
    layer: (config: SqliteNodeConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, acquire(config, names), dialect(names)),
    layerConfig: (config: Config.Wrap<SqliteNodeConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => acquire(settings, names), dialect(names)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
