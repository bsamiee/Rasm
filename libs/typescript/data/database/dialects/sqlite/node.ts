import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-node';
import { Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteNode = Engine.driver(
    SqliteClient.SqliteClient,
    ({ extensions = [], ...config }: SqliteClient.SqliteClientConfig & { readonly extensions?: readonly string[] | undefined }) =>
        FileSystem.FileSystem.use((files) => files.makeDirectory(dirname(config.filename), { recursive: true })).pipe(
            Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create the folder of ${config.filename}`, operation: 'connect' }) })),
            Effect.when(Effect.sync(() => config.readonly !== true && /^(?!file:|:memory:$)./u.test(config.filename))),
            Effect.andThen(SqliteClient.make(config)),
            Effect.tap((client) => Effect.forEach(extensions, client.loadExtension, { discard: true })),
        ),
    sqliteDialect,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteNode };
