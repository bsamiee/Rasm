import { basename, dirname, extname, join, resolve } from 'node:path';
import { cloneFile } from '@rasm/files/clone-file';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Option, PathFilter, Schema, Struct } from 'effect';
import { findPlugInFolder } from '#/find-plug-in-folder';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select('[!.]*.yak');

// --- [TYPES] ---------------------------------------------------------------------------

const YakFiles = Schema.fromJsonString(Schema.Struct(Struct.Record(['mac', 'win'], Schema.optionalKey(Schema.NonEmptyArray(NxWorkspace.Root.check(Schema.makeFilter(NxWorkspace.isContained)))))).check(Schema.isMinProperties(1)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const stagePublish = Effect.fnUntraced(function* (publishRoot: string, archives: ReadonlyMap<string, string>) {
    const fs = yield* FileSystem.FileSystem;
    const stage = yield* fs.makeTempDirectoryScoped();
    yield* cloneFile(publishRoot, stage, { recursive: true, dereference: true, filter: (path) => extname(path).toLowerCase() !== '.yak' }).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${publishRoot}`)));
    for (const [library, archive] of archives) {
        const locations = yield* fs.glob(PathFilter.select(`**/${library}`), { root: stage });
        yield* Effect.forEach(locations, (file) => cloneFile(archive, join(stage, dirname(file), basename(archive))), { discard: true });
    }
    return stage;
});

const packageName = (archive: string) => /^(?<name>[\w\-]+)-\d+\./v.exec(archive)?.groups?.['name']?.toLowerCase();

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const packExecutor = executor(
    Schema.Struct({
        source: findPlugInFolder.option,
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative directory receiving the new Yak archives in place of earlier ones' }),
        platform: executor.withDefault(Schema.Literals(['mac', 'win', 'any']), 'any', 'Yak --platform target derived from MSBuild SupportedPlatform when yak-files.json is absent'),
        outputs: executor.outputs,
    }).annotate({ description: "Builds Rhino Yak archives from the project's publish directory, with the same bytes for the same files" }),
    function* ({ source, outputPath, platform, __unparsed__ }, context) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* Effect.cached(context.files);
        const publishRoot = yield* findPlugInFolder({ ...context, files }, source);
        const destination = resolve(context.root, outputPath);
        const listed = yield* NxWorkspace.decodeOptionalFile(YakFiles, 'yak-files.json', { root: publishRoot });
        const packages = Option.match(listed, { onNone: () => [[platform, undefined] as const], onSome: (lists) => Struct.keys(lists).map((system) => [system, lists[system]] as const) });
        const outputs = context.configurationName === 'release' && Option.match(listed, { onNone: () => platform !== 'win', onSome: ({ mac }) => mac !== undefined }) ? yield* files : [];
        const archives = new Map<string, string>(outputs.filter((file) => extname(file) === '.mtl4archive').map((file) => [`lib${basename(file, '.mtl4archive')}.dylib`, resolve(context.root, file)] as const));
        const earlier = yield* fs.glob(YAK_ARCHIVES, { root: destination });
        const built = yield* Effect.forEach(
            packages,
            Effect.fnUntraced(function* ([system, paths]: (typeof packages)[number]) {
                const stage = yield* paths === undefined
                    ? stagePublish(publishRoot, archives)
                    : install.stage(
                          paths.flatMap((file) => {
                              const beside = system === 'mac' ? Array.fromNullishOr(archives.get(basename(file))).map((archive) => [join(dirname(file), basename(archive)), archive] as const) : [];
                              return [[file, join(publishRoot, file)] as const, ...beside];
                          }),
                      );
                yield* runProcess(['yak', 'build', '--platform', system, ...__unparsed__], { cwd: stage });
                const archive = yield* NxError.single(yield* fs.glob(YAK_ARCHIVES, { root: stage }), 'archive of yak build', context.project.name);
                const name = yield* Effect.fromNullishOr(packageName(archive)).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Invalid Yak archive filename: ${archive}`)));
                const sourceFile = join(stage, archive);
                yield* ZipArchive.normalize(sourceFile);
                const output = earlier.includes(archive) ? archive : (earlier.find((file) => file.toLowerCase() === archive.toLowerCase()) ?? archive);
                return { name, output, sourceFile };
            }),
        );
        const removed = earlier.filter((file) => built.some(({ name }) => name === packageName(file)) && !built.some(({ output }) => output === file));
        yield* install([...built.map(({ output, sourceFile }) => [sourceFile, join(destination, output)] as const), ...removed.map((file) => [undefined, join(destination, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packExecutor };
