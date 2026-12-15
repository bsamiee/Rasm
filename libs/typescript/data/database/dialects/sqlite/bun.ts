import { dirname } from 'node:path';
import { SqliteClient } from '@effect/sql-sqlite-bun';
import { Effect, FileSystem } from 'effect';
import { SqlError } from 'effect/sql';
import { sqliteDialect } from '#/dialects/sqlite/dialect';
import { Engine } from '#/engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SqliteBun = Engine.driver(
    SqliteClient.SqliteClient,
    ({ extensions = [], ...config }: SqliteClient.SqliteClientConfig & { readonly extensions?: readonly string[] | undefined }) =>
        FileSystem.FileSystem.use((files) => files.makeDirectory(dirname(config.filename.trim()), { recursive: true })).pipe(
            Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create the folder of ${config.filename}`, operation: 'connect' }) })),
            Effect.when(Effect.sync(() => config.readonly !== true && config.readwrite !== false && config.create !== false && /^(?!file:|:memory:$)./v.test(config.filename.trim()))),
            Effect.andThen(SqliteClient.make(config)),
            Effect.tap((client) => Effect.andThen(client`PRAGMA foreign_keys = ON`, Effect.forEach(extensions, client.loadExtension, { discard: true }))),
        ),
    sqliteDialect,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SqliteBun };
