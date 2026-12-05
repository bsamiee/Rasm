import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-node';
import { type Config, Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite';

// --- [TYPES] ---------------------------------------------------------------------------

type SqliteNodeConfig = Omit<SqliteClient.SqliteClientConfig, keyof Engine['Service']['names']> & {
    readonly extensions?: readonly string[];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const acquire = ({ extensions, ...config }: SqliteNodeConfig, names: Engine['Service']['names']) => {
    const client = SqliteClient.make({ ...config, ...names }).pipe(Effect.tap((opened) => (extensions === undefined ? Effect.void : Effect.forEach(extensions, opened.loadExtension, { discard: true }))));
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
    layer: (config: SqliteNodeConfig, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provide(SqliteClient.SqliteClient, acquire(config, names), (client) => sqliteDialect(names, { open: client.config.readonly !== true && client.config.filename !== ':memory:' })),
    layerConfig: (config: Config.Wrap<SqliteNodeConfig>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(SqliteClient.SqliteClient, config, (settings) => acquire(settings, names), (client) => sqliteDialect(names, { open: client.config.readonly !== true && client.config.filename !== ':memory:' })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
