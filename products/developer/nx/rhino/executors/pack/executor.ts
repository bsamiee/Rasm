import { constants, cp } from 'node:fs/promises';
import { basename, dirname, extname, join, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, PathFilter, Predicate, Schema, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select('[!.]*.yak');
const MANIFEST = 'manifest.yml';

// --- [OPERATIONS] ----------------------------------------------------------------------

const packageName = (archive: string) => /^(?<name>[\w\-]+)-\d+\./v.exec(archive)?.groups?.['name']?.toLowerCase();

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const packYak = executor(
    Schema.Struct({
        source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: `Published project directory containing ${MANIFEST} and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted` }),
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative directory receiving the new Yak archives in place of earlier ones' }),
        platform: executor.defaulted(Schema.Literals(['mac', 'win', 'any']), 'any', 'Yak --platform target derived from MSBuild SupportedPlatform'),
        outputs: executor.outputs,
    }).annotate({ description: "Builds a Rhino Yak archive from the project's publish directory for its supported platforms" }),
    function* ({ source, outputPath, platform, __unparsed__ }, { files, project, root }) {
        const fs = yield* FileSystem.FileSystem;
        const manifest = yield* UndefinedOr.match(source, {
            onDefined: (dir) => Effect.succeed(resolve(root, dir, MANIFEST)),
            onUndefined: () =>
                files.pipe(
                    Effect.map(Array.filter((file) => basename(file) === MANIFEST)),
                    Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: `${MANIFEST} in publish output` }, project.name)),
                    Effect.map(([file]) => resolve(root, file)),
                ),
        });
        const published = dirname(manifest);
        const destination = resolve(root, outputPath);
        yield* fs.stat(manifest).pipe(
            Effect.filterOrFail(({ type }) => type === 'File'),
            Effect.mapError(() => new Cause.NoSuchElementError(`${published}: ${basename(manifest)} missing in publish output`)),
        );
        const stage = yield* fs.makeTempDirectoryScoped();
        yield* Effect.tryPromise({ try: () => cp(published, stage, { recursive: true, dereference: true, mode: constants.COPYFILE_FICLONE, filter: (at) => extname(at).toLowerCase() !== '.yak' }), catch: (cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${published}`) });
        yield* run(['yak', 'build', '--platform', platform, ...__unparsed__], { cwd: stage });
        const [built] = yield* fs.glob(YAK_ARCHIVES, { root: stage }).pipe(Effect.filterOrFail(Predicate.isTupleOf(1), () => new Cause.NoSuchElementError(`yak build must write one .yak archive from ${published}`)));
        const name = yield* Effect.fromNullishOr(packageName(built)).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Invalid Yak archive filename: ${built}`)));
        const held = (yield* fs.glob(YAK_ARCHIVES, { root: destination })).filter((file) => packageName(file) === name);
        const output = held.includes(built) ? built : (held.find((file) => file.toLowerCase() === built.toLowerCase()) ?? built);
        yield* install([[join(stage, built), join(destination, output)], ...held.filter((file) => file !== output).map((file) => [undefined, join(destination, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packYak };
