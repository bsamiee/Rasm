import { posix } from 'node:path';
import { type ExecutorContext, normalizePath, type ProjectGraphProjectNode } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, type Cause, Effect, FileSystem, flow, Option, Path, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = (file: string) => flow(Schema.decodeEffect(UxpManifest.Package), Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)));

const locate = Effect.fnUntraced(function* ({ root, project, ...context }: Pick<ExecutorContext, 'root'> & { readonly project: ProjectGraphProjectNode; readonly sources: Effect.Effect<readonly string[], Cause.NoSuchElementError> }) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const sources = (yield* context.sources).map(normalizePath);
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
        entries: sources.flatMap((source) => Option.firstSomeOf([Option.liftPredicate(posix.relative(folder, source), NxWorkspace.isContained), Option.fromNullishOr(/(?<=^|\/)[^/]*\.uxpaddon(?=\/|$).*/u.exec(source)?.[0])]).pipe(Option.product(Option.some(path.join(root, source))), Option.toArray)),
    }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const locateManifests = Object.assign(locate, { decode });

// --- [EXPORTS] -------------------------------------------------------------------------

export { locateManifests };
