import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-node';
import { Config, Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { Engine } from '#/engine';
import { Sqlite } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteNodeConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialect = (names: Engine['Service']['names']): Engine['Service'] => ({ ...Sqlite, names, plan: Sqlite.plan([]) });
const acquire = (config: SqliteNodeConfig, names: Engine['Service']['names']) => {
    const client = SqliteClient.make({ ...config, ...names });
    if (config.filename === ':memory:' || config.filename === '' || config.filename.startsWith('file:') || config.readonly === true) {
        return client;
    }
    const folder = dirname(config.filename);
    return FileSystem.FileSystem.use((files) => files.makeDirectory(folder, { recursive: true })).pipe(
        Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create directory ${folder}`, operation: 'connect' }) })),
        Effect.andThen(client),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteNode = {
    layer: (config: SqliteNodeConfig, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, acquire(config, names), () => dialect(names)),
    layerConfig: (config: Config.Wrap<SqliteNodeConfig>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(SqliteClient.SqliteClient, Config.unwrap(config).pipe(Effect.flatMap((settings) => acquire(settings, names))), () => dialect(names)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
