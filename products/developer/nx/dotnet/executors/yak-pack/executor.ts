import { cp } from 'node:fs/promises';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Path, PathFilter, Schema } from 'effect';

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
    function* ({ source, outputPath, platform, __unparsed__: words }, { root }) {
        const [path, fs] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
        const [sourceDir, destination] = [path.resolve(root, source), path.resolve(root, outputPath)];
        const hasManifest = yield* Effect.match(fs.stat(path.join(sourceDir, 'manifest.yml')), { onFailure: () => false, onSuccess: ({ type }) => type === 'File' });
        yield* hasManifest ? Effect.void : Effect.fail(new Cause.NoSuchElementError(`${sourceDir}: manifest.yml missing in publish output`));
        const stage = yield* fs.makeTempDirectoryScoped();
        yield* Effect.tryPromise({
            try: () => cp(sourceDir, stage, { recursive: true, dereference: true, filter: (at) => path.extname(at).toLowerCase() !== '.yak' }),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${sourceDir}`),
        });
        yield* run(['yak', 'build', ...(platform === 'any' ? [] : ['--platform', platform]), ...words], { cwd: stage });
        const archives = yield* fs.glob(YAK_ARCHIVES, { root: stage });
        return yield* Array.match(archives, {
            onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`yak build wrote no .yak archive from ${source}`)),
            onNonEmpty: Effect.fnUntraced(function* (built) {
                yield* fs.makeDirectory(destination, { recursive: true });
                const earlier = yield* fs.glob(YAK_ARCHIVES, { root: destination });
                yield* Effect.forEach(earlier, (file) => fs.remove(path.join(destination, file)), { concurrency: 'unbounded', discard: true });
                yield* Effect.forEach(built, (file) => fs.copyFile(path.join(stage, file), path.join(destination, file)), { concurrency: 'unbounded', discard: true });
            }),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packYak };
