import { Effect, FileSystem, Path } from 'effect';
import { type SqlClient, SqlError } from 'effect/sql';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openDatabaseFile =
    <C extends { readonly filename: string; readonly readonly?: boolean | undefined; readonly readwrite?: boolean | undefined; readonly create?: boolean | undefined }, S extends SqlClient.SqlClient & { readonly loadExtension: (path: string) => Effect.Effect<void, SqlError.SqlError> }, R>(
        make: (config: C) => Effect.Effect<S, SqlError.SqlError, R>,
    ) =>
    (config: C & { readonly extensions?: readonly string[] | undefined }) => {
        const { filename, extensions = [], readonly = false, readwrite = true, create = true } = config;
        const created = Effect.all([FileSystem.FileSystem, Path.Path]).pipe(
            Effect.flatMap(([files, path]) => files.makeDirectory(path.dirname(filename), { recursive: true })),
            Effect.mapError((cause) => SqlError.SqlError.make({ reason: SqlError.ConnectionError.make({ cause, message: `Failed to create the folder of ${filename}`, operation: 'connect' }) })),
        );
        return (!readonly && readwrite && create && /^(?!file:|:memory:$)./v.test(filename) ? created : Effect.void).pipe(
            Effect.andThen(make(config)),
            Effect.tap((client) => Effect.forEach(extensions, client.loadExtension, { discard: true })),
        );
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { openDatabaseFile };
