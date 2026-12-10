import { hash } from 'node:crypto';
import { join } from 'node:path';
import { Cause, Effect, FileSystem, Formatter } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = join(import.meta.dirname, '../../../../.artifacts/bench/adobe/fixtures');

// --- [COMPOSITION] ---------------------------------------------------------------------

const FixtureCache = {
    build: Effect.fnUntraced(function* <E, R>(name: string, { extension, spec, build }: { readonly extension: string; readonly spec: object; readonly build: (target: { readonly folder: string; readonly path: string }) => Effect.Effect<unknown, E, R> }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = join(ROOT, hash('sha256', Formatter.formatJson({ name, spec })).slice(0, 16));
        const destination = join(directory, `${name}.${extension}`);
        const valid = (file: string) =>
            fs.stat(file).pipe(
                Effect.map(({ type, size }) => type === 'File' && size > 0n),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
            );
        yield* Effect.when(
            Effect.gen(function* () {
                yield* fs.makeDirectory(directory, { recursive: true });
                const staging = yield* fs.makeTempDirectoryScoped({ directory });
                const target = join(staging, `${name}.${extension}`);
                yield* build({ folder: staging, path: target });
                yield* new Cause.IllegalArgumentError(`Fixture ${name} was not written or is empty`).pipe(Effect.when(Effect.map(valid(target), (ok) => !ok)));
                yield* fs.rename(target, destination);
            }).pipe(Effect.scoped),
            Effect.map(valid(destination), (ok) => !ok),
        );
        return destination;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FixtureCache };
