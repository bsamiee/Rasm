import { extname, join, resolve } from 'node:path';
import { cloneFile } from '@rasm/files/clone-file';
import { install } from '@rasm/nx/delivery/install';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Cause, Effect, FileSystem, PathFilter, Schema } from 'effect';
import { findPlugInFolder } from '#/find-plug-in-folder';

// --- [VALUES] --------------------------------------------------------------------------

const YAK_ARCHIVES = PathFilter.select('[!.]*.yak');

// --- [OPERATIONS] ----------------------------------------------------------------------

const packageName = (archive: string) => /^(?<name>[\w\-]+)-\d+\./v.exec(archive)?.groups?.['name']?.toLowerCase();

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const packExecutor = executor(
    Schema.Struct({
        source: findPlugInFolder.option,
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative directory receiving the new Yak archives in place of earlier ones' }),
        platform: executor.withDefault(Schema.Literals(['mac', 'win', 'any']), 'any', 'Yak --platform target derived from MSBuild SupportedPlatform'),
        outputs: executor.outputs,
    }).annotate({ description: "Builds a Rhino Yak archive from the project's publish directory for its supported platforms, with the same bytes for the same files" }),
    function* ({ source, outputPath, platform, __unparsed__ }, context) {
        const fs = yield* FileSystem.FileSystem;
        const publishRoot = yield* findPlugInFolder(context, source);
        const destination = resolve(context.root, outputPath);
        const stage = yield* fs.makeTempDirectoryScoped();
        yield* cloneFile(publishRoot, stage, { recursive: true, dereference: true, filter: (path) => extname(path).toLowerCase() !== '.yak' }).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to stage Yak package from ${publishRoot}`)));
        yield* runProcess(['yak', 'build', '--platform', platform, ...__unparsed__], { cwd: stage });
        const builtArchive = yield* NxError.single(yield* fs.glob(YAK_ARCHIVES, { root: stage }), 'archive of yak build', context.project.name);
        const name = yield* Effect.fromNullishOr(packageName(builtArchive)).pipe(Effect.mapError(() => new Cause.IllegalArgumentError(`Invalid Yak archive filename: ${builtArchive}`)));
        yield* ZipArchive.normalize(join(stage, builtArchive));
        const earlierArchives = (yield* fs.glob(YAK_ARCHIVES, { root: destination })).filter((file) => packageName(file) === name);
        const output = earlierArchives.includes(builtArchive) ? builtArchive : (earlierArchives.find((file) => file.toLowerCase() === builtArchive.toLowerCase()) ?? builtArchive);
        yield* install([[join(stage, builtArchive), join(destination, output)], ...earlierArchives.filter((file) => file !== output).map((file) => [undefined, join(destination, file)] as const)]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packExecutor };
