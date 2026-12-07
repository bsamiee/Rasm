import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-bun';
import { Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { Engine } from '#/engine';
import { sqliteDialect } from '#/sqlite/dialect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteBun = Engine.driver(
    SqliteClient.SqliteClient,
    Effect.fnUntraced(function* ({ extensions = [], ...config }: SqliteClient.SqliteClientConfig & { readonly extensions?: readonly string[] | undefined }) {
        yield* FileSystem.FileSystem.use((files) => files.makeDirectory(dirname(config.filename.trim()), { recursive: true })).pipe(
            Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create the folder of ${config.filename}`, operation: 'connect' }) })),
            Effect.when(Effect.succeed(config.readonly !== true && config.readwrite !== false && config.create !== false && /^(?!file:|:memory:$)./u.test(config.filename.trim()))),
        );
        const client = yield* SqliteClient.make(config);
        yield* client`PRAGMA foreign_keys = ON`;
        yield* Effect.forEach(extensions, client.loadExtension, { discard: true });
        return client;
    }),
    (client, names) => sqliteDialect(names, { file: client.config }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteBun };
