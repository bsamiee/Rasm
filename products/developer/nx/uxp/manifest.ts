import { posix } from 'node:path';
import { createProjectFileMapUsingProjectGraph, type ExecutorContext, normalizePath, type ProjectGraphProjectNode } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { Array, type Cause, Effect, FileSystem, flow, Option, Path, Schema, SemVer, Struct } from 'effect';
import { UxpError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Version = Schema.SemVerFromString.check(Schema.makeFilter((version) => !(SemVer.isPrerelease(version) || SemVer.hasBuild(version)), { expected: 'major.minor.patch' }));
const Host = Schema.Struct({ app: Schema.NonEmptyString, minVersion: Version, maxVersion: Schema.optionalKey(Version) });

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    manifestVersion: Schema.Literals([4, 5, 6]),
    id: Schema.NonEmptyString,
    name: Schema.NonEmptyString,
    version: Version,
    main: Schema.optionalKey(Schema.String),
    host: Schema.Union([Host, Schema.NonEmptyArray(Host)]),
}) {
    static readonly file = 'manifest.json';
    static readonly #json = Schema.decodeEffect(Schema.fromJsonString(Manifest));
    static readonly decode = (file: string) => flow(Manifest.#json, Effect.mapError(UxpError.of({ _tag: 'Undecodable' }, file)));
    static readonly locate = Effect.fnUntraced(function* ({ root, project, projectGraph, files }: Pick<ExecutorContext, 'root' | 'projectGraph'> & { readonly project: ProjectGraphProjectNode; readonly files: Effect.Effect<readonly string[], Cause.NoSuchElementError> }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const sources = yield* files.pipe(
            Effect.filterOrElse(Array.isReadonlyArrayNonEmpty, () => Effect.tryPromise({ try: () => createProjectFileMapUsingProjectGraph(projectGraph), catch: UxpError.of({ _tag: 'Unavailable' }, 'project file map') }).pipe(Effect.map((owned) => Array.map(owned[project.name] ?? [], Struct.get('file'))))),
            Effect.map(Array.map(normalizePath)),
        );
        const found = yield* Effect.filterMapEffect(
            sources.filter((file) => posix.basename(file) === Manifest.file),
            (file) =>
                fs.readFileString(path.join(root, file)).pipe(
                    Effect.flatMap(Manifest.decode(file)),
                    Effect.map((manifest) => ({ manifest, folder: posix.dirname(file) })),
                    Effect.result,
                ),
            { concurrency: 'unbounded' },
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => UxpError.of({ _tag: 'Missing', file: Manifest.file }, project.name)()));
        return Array.map(found, ({ manifest, folder }) => ({
            manifest,
            folder: path.join(root, folder),
            entries: sources.flatMap((source) => Option.firstSomeOf([Option.liftPredicate(posix.relative(folder, source), paths.isContained), Option.fromNullishOr(/(?<=^|\/)[^/]*\.uxpaddon(?=\/|$).*/u.exec(source)?.[0])]).pipe(Option.product(Option.some(path.join(root, source))), Option.toArray)),
        }));
    });

    get hosts() {
        return Array.ensure(this.host);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Manifest };
