import { posix } from 'node:path';
import { createProjectFileMapUsingProjectGraph, type ExecutorContext, normalizePath, type ProjectGraphProjectNode } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { paths } from '@rasm/nx/workspace/paths';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, type Cause, Effect, FileSystem, flow, Option, Path, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = (file: string) => flow(Schema.decodeEffect(UxpManifest.Package), Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));

const locate = Effect.fnUntraced(function* ({ root, project, projectGraph, files }: Pick<ExecutorContext, 'root' | 'projectGraph'> & { readonly project: ProjectGraphProjectNode; readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError> }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const sources = yield* files.pipe(
        Effect.filterOrElse(Array.isReadonlyArrayNonEmpty, () => Effect.tryPromise({ try: () => createProjectFileMapUsingProjectGraph(projectGraph), catch: NxError.from({ _tag: 'Unavailable' }, 'project file map') }).pipe(Effect.map((owned) => Array.map(owned[project.name] ?? [], Struct.get('file'))))),
        Effect.map(Array.map(normalizePath)),
    );
    const found = yield* Effect.filterMapEffect(
        sources.filter((file) => posix.basename(file) === UxpManifest.file),
        (file) =>
            fs.readFileString(path.join(root, file)).pipe(
                Effect.flatMap(decode(file)),
                Effect.map((manifest) => ({ manifest, folder: posix.dirname(file) })),
                Effect.result,
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: UxpManifest.file }, project.name)));
    return Array.map(found, ({ manifest, folder }) => ({
        manifest,
        folder: path.join(root, folder),
        entries: sources.flatMap((source) => Option.firstSomeOf([Option.liftPredicate(posix.relative(folder, source), paths.isContained), Option.fromNullishOr(/(?<=^|\/)[^/]*\.uxpaddon(?=\/|$).*/u.exec(source)?.[0])]).pipe(Option.product(Option.some(path.join(root, source))), Option.toArray)),
    }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const locateManifests = Object.assign(locate, { decode });

// --- [EXPORTS] -------------------------------------------------------------------------

export { locateManifests };
