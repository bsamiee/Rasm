import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-node';
import { Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ON_DISK = /^(?!file:|:memory:$)./u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteNode = Engine.driver(
    SqliteClient.SqliteClient,
    Effect.fnUntraced(function* ({ extensions = [], ...config }: SqliteClient.SqliteClientConfig & { readonly extensions?: readonly string[] | undefined }) {
        yield* config.readonly !== true && ON_DISK.test(config.filename)
            ? FileSystem.FileSystem.use((files) => files.makeDirectory(dirname(config.filename), { recursive: true })).pipe(Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create the folder of ${config.filename}`, operation: 'connect' }) })))
            : Effect.void;
        const client = yield* SqliteClient.make(config);
        yield* Effect.forEach(extensions, client.loadExtension, { discard: true });
        return client;
    }),
    sqliteDialect,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
