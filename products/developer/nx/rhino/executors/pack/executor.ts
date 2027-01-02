import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { cloneFile } from '@rasm/files/clone-file';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Option, PathFilter, Record, Schema, Struct } from 'effect';
import { Yak } from '#/yak';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select(Yak.archives);

// --- [OPERATIONS] ----------------------------------------------------------------------

const packageName = (archive: string) => /^(?<name>[\w\-]+)-\d+\./v.exec(archive)?.groups?.['name']?.toLowerCase();

// --- [COMPOSITION] ---------------------------------------------------------------------

const packExecutor = executor(
    Schema.Struct({
        source: Yak.source,
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative directory receiving the new Yak archives in place of earlier ones' }),
        platform: executor.withDefault(Schema.Literals(Yak.targets), 'any', 'Yak --platform target derived from MSBuild SupportedPlatform when yak-files.json is absent'),
        archives: Schema.optionalKey(Schema.Record(Schema.String, Schema.NonEmptyString)).annotate({ description: 'Pipeline archive filename for each native library in a release' }),
        outputs: executor.outputs,
    }).annotate({ description: "Builds Rhino Yak archives from the project's publish directory, with the same bytes for the same files" }),
    function* ({ source, outputPath, platform, archives, __unparsed__ }, context) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* Effect.cached(context.files);
        const { folder, distributions } = yield* Yak.published({ ...context, files }, source);
        const destination = resolve(context.root, outputPath);
        const packages = Option.match(distributions, { onNone: () => [[platform, undefined] as const], onSome: (lists) => Struct.keys(lists).map((system) => [system, lists[system]] as const) });
        const outputs = context.configurationName === 'release' && archives !== undefined ? yield* files : [];
        const external = new Map(
            outputs
                .map((file) => resolve(context.root, file))
                .filter((file) => !NxWorkspace.isContained(relative(folder, file)))
                .map((file) => [basename(file), file]),
        );
        const pipelines = new Map(Record.toEntries(archives ?? {}).flatMap(([library, archive]) => Array.fromNullishOr(external.get(archive)).map((file) => [library, file] as const)));
        const earlier = yield* fs.glob(YAK_ARCHIVES, { root: destination });
        const built = yield* Effect.forEach(
            packages,
            Effect.fnUntraced(function* ([system, paths]: (typeof packages)[number]) {
                const stage = yield* paths === undefined
                    ? Effect.tap(fs.makeTempDirectoryScoped(), (root) => cloneFile(folder, root, { recursive: true, dereference: true, filter: (path) => extname(path).toLowerCase() !== '.yak' }).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${folder}`))))
                    : install.stage(paths.map((file) => [file, join(folder, file)] as const));
                const libraries = system === Yak.platforms.win32 || pipelines.size === 0 ? [] : (paths ?? (yield* install.files(stage)));
                yield* Effect.all(
                    libraries.flatMap((file) => Array.fromNullishOr(pipelines.get(basename(file))).map((archive) => cloneFile(archive, join(stage, dirname(file), basename(archive))))),
                    { concurrency: 'unbounded', discard: true },
                );
                yield* runProcess(['yak', 'build', '--platform', system, ...__unparsed__], { cwd: stage });
                const archive = yield* NxError.single(yield* fs.glob(YAK_ARCHIVES, { root: stage }), 'archive of yak build', context.project.name);
                const name = yield* Effect.fromNullishOr(packageName(archive)).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Invalid Yak archive filename: ${archive}`)));
                const sourceFile = join(stage, archive);
                yield* ZipArchive.normalize(sourceFile);
                const lower = archive.toLowerCase();
                const output = earlier.includes(archive) ? archive : (earlier.find((file) => file.toLowerCase() === lower) ?? archive);
                return { name, output, sourceFile };
            }),
        );
        const removed = earlier.filter((file) => built.some(({ name }) => name === packageName(file)) && !built.some(({ output }) => output === file));
        yield* install([...built.map(({ output, sourceFile }) => [sourceFile, join(destination, output)] as const), ...removed.map((file) => [undefined, join(destination, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packExecutor };
