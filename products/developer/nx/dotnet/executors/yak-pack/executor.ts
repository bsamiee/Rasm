import { cp } from 'node:fs/promises';
import { extname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, PathFilter, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select('*.[yY][aA][kK]');

// --- [COMPOSITION] ---------------------------------------------------------------------

const packYak = executor(
    Schema.Struct({
        source: Schema.NonEmptyString.annotate({ description: 'Published project directory containing manifest.yml and plug-in outputs, relative to the workspace root' }),
        outputPath: Schema.NonEmptyString.annotate({ description: 'Directory receiving built .yak archives, relative to the workspace root, earlier .yak files removed first' }),
        platform: Schema.Literals(['mac', 'win', 'any'])
            .annotate({ description: 'Yak --platform target derived from MSBuild SupportedPlatform', default: 'any' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed('any' as const))),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
    }).annotate({
        description: "Builds a Rhino Yak archive from the project's publish directory for its supported MSBuild platforms",
    }),
    function* ({ source, outputPath, platform, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const published = resolve(root, source);
        const destination = resolve(root, outputPath);
        yield* fs.stat(join(published, 'manifest.yml')).pipe(
            Effect.filterOrFail(({ type }) => type === 'File'),
            Effect.mapError(() => new Cause.NoSuchElementError(`${published}: manifest.yml missing in publish output`)),
        );
        const stage = yield* fs.makeTempDirectoryScoped();
        yield* Effect.tryPromise({
            try: () => cp(published, stage, { recursive: true, dereference: true, filter: (at) => extname(at).toLowerCase() !== '.yak' }),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${published}`),
        });
        yield* run(['yak', 'build', ...(platform === 'any' ? [] : ['--platform', platform]), ...__unparsed__], { cwd: stage });
        const built = yield* fs.glob(YAK_ARCHIVES, { root: stage }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`yak build wrote no .yak archive from ${source}`)));
        yield* fs.makeDirectory(destination, { recursive: true });
        yield* fs.glob(YAK_ARCHIVES, { root: destination }).pipe(Effect.flatMap(Effect.forEach((archive) => fs.remove(join(destination, archive)), { concurrency: 'unbounded', discard: true })));
        yield* Effect.forEach(built, (archive) => fs.copyFile(join(stage, archive), join(destination, archive)), { concurrency: 'unbounded', discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packYak };
