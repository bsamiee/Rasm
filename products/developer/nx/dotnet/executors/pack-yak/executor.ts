import { cp } from 'node:fs/promises';
import { extname, join, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, PathFilter, Predicate, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select('[!.]*.yak');

// --- [OPERATIONS] ----------------------------------------------------------------------

const packageName = (archive: string) => /^(?<name>[A-Za-z0-9_-]+)-\d+\./u.exec(archive)?.groups?.['name']?.toLowerCase();

// --- [COMPOSITION] ---------------------------------------------------------------------

const packYak = executor(
    Schema.Struct({
        source: Schema.NonEmptyString.annotate({ description: 'Published project directory containing manifest.yml and plug-in outputs, relative to the workspace root' }),
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative directory receiving the new Yak archives in place of earlier ones' }),
        platform: Schema.Literals(['mac', 'win', 'any'])
            .annotate({ description: 'Yak --platform target derived from MSBuild SupportedPlatform', default: 'any' })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed('any' as const))),
        outputs: executor.outputs,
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
        yield* run(['yak', 'build', '--platform', platform, ...__unparsed__], { cwd: stage });
        const [built] = yield* fs.glob(YAK_ARCHIVES, { root: stage }).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), () => new Cause.NoSuchElementError(`yak build must write one .yak archive from ${source}`)));
        const name = yield* Effect.fromNullishOr(packageName(built)).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Invalid Yak archive filename: ${built}`)));
        const previous = yield* fs.glob(YAK_ARCHIVES, { root: destination }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
        const obsolete = previous.filter((file) => file.toLowerCase() !== built.toLowerCase() && packageName(file) === name);
        yield* install([[join(stage, built), join(destination, built)], ...obsolete.map((file) => [undefined, join(destination, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packYak };
