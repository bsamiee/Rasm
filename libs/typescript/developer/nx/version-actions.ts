import { dirname, join, relative } from 'node:path';
import { joinPathFragments, type ProjectGraph, type ProjectGraphDependency, type Tree } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, Match, Option, Predicate, type Record, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';
import { type AfterAllProjectsVersioned, type ResolveVersionForDependency, VersionActions } from 'nx/release';
import { NxError } from '#/errors';
import { Runtime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const DEPENDENCY_REASONS: ReadonlySet<string> = new Set(['DEPENDENCY_WAS_BUMPED', 'DEPENDENCY_ACROSS_GROUPS_WAS_BUMPED', 'OTHER_PROJECT_IN_FIXED_GROUP_WAS_BUMPED_DUE_TO_DEPENDENCY']);

// --- [TYPES] ---------------------------------------------------------------------------

type DependencyCollection = Extract<VersionActions['finalConfigForProject']['preserveMatchingDependencyRanges'], readonly string[]>[number];
type VersionActionsConstructor = new (...args: ConstructorParameters<typeof VersionActions>) => VersionActions;
type ActionEffect<A> = Effect.Effect<A, Error | readonly Error[], Runtime['Services']>;
type Source = { readonly text: string; readonly file: string };
type ActionsContext<O, A, F> = {
    readonly actions: VersionActions;
    readonly tree: Tree;
    readonly options: O;
    readonly root: string;
    readonly manifestPath: (fallback?: string) => string;
    readonly manifestsToUpdate: readonly string[];
    readonly read: (file?: string) => Effect.Effect<Source & { readonly manifest: A }, F | Cause.NoSuchElementError, Runtime['Services']>;
};
type Members<O, A, F> = Partial<{
    readonly validate: (ctx: ActionsContext<O, A, F>) => ActionEffect<void>;
    readonly readSource: (ctx: ActionsContext<O, A, F>) => ActionEffect<{ readonly currentVersion: string; readonly manifestPath: string } | null>;
    readonly readVersion: (manifest: Source & { readonly manifest: A }, ctx: ActionsContext<O, A, F>) => ActionEffect<string>;
    readonly readRegistry: (ctx: ActionsContext<O, A, F>, metadata: Record.ReadonlyRecord<string, unknown>) => ActionEffect<{ readonly currentVersion: string | null; readonly logText: string } | null>;
    readonly writeVersion: (manifest: Source & { readonly manifest: A }, version: string, ctx: ActionsContext<O, A, F>) => ActionEffect<string>;
    readonly updateVersion: (manifest: Source & { readonly manifest: A }, version: string, ctx: ActionsContext<O, A, F>) => ActionEffect<readonly Source[]>;
    readonly readDependencies: (ctx: ActionsContext<O, A, F>, projectGraph: ProjectGraph) => ActionEffect<readonly ProjectGraphDependency[]>;
    readonly readDependency: (ctx: ActionsContext<O, A, F>, projectGraph: ProjectGraph, dependencyProjectName: string) => ActionEffect<{ readonly currentVersion: string | null; readonly dependencyCollection: string | null }>;
    readonly updateDependencies: (ctx: ActionsContext<O, A, F>, update: { readonly projectGraph: ProjectGraph; readonly dependenciesToUpdate: Record.ReadonlyRecord<string, string>; readonly resolveVersion: ResolveVersionForDependency | undefined }) => ActionEffect<readonly Source[]>;
}>;

type versionActions = { readonly Class: VersionActionsConstructor; readonly DependencyCollection: DependencyCollection };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStableVersion = Schema.SemVerFromString.check(Schema.makeFilter((version) => !SemVer.isPrerelease(version) && !SemVer.hasBuild(version), { expected: 'major.minor.patch' })).pipe(Schema.decodeEffect);

const readText = (tree: Tree, file: string) => Effect.fromOption(Option.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} does not exist`));
const commit = (tree: Tree, edits: readonly Source[]) =>
    edits
        .filter(({ file, text }) => tree.read(file, 'utf-8') !== text)
        .map(({ file, text }) => {
            tree.write(file, text);
            return `Updated ${file}`;
        });

const versionActions = Object.assign(
    <O, E, A, F extends Error | readonly Error[]>(spec: { readonly options: Schema.Codec<O, E>; readonly manifests: readonly string[] | ((actions: VersionActions, options: O) => readonly string[] | null) | null; readonly decode: (source: Source) => Effect.Effect<A, F, Runtime['Services']> }) =>
        (members: Members<O, A, F>): VersionActionsConstructor => {
            const { options, manifests, decode } = spec;
            const { validate, readSource, readVersion, readRegistry, updateVersion, writeVersion, readDependencies, readDependency, updateDependencies } = members;
            const decodeSync = Schema.decodeUnknownSync(options);
            const parsed = new Map<string, Source & { readonly manifest: A }>();
            const parse = ({ text, file }: Source) => {
                const held = parsed.get(file);
                return held?.text === text
                    ? Effect.succeed(held)
                    : decode({ text, file }).pipe(
                          Effect.map((manifest) => ({ text, file, manifest })),
                          Effect.tap((read) => Effect.sync(() => parsed.set(file, read))),
                      );
            };
            return class extends VersionActions {
                override readonly excludeManifestsFromFormatting = true;
                #initialized = false;
                #decodedOptions: Option.Option<O> = Option.none();
                readonly #readOptions = (): O =>
                    Option.getOrElse(this.#decodedOptions, () => {
                        const value = decodeSync(this.finalConfigForProject.versionActionsOptions ?? {});
                        this.#decodedOptions = Option.some(value);
                        return value;
                    });
                readonly #run = <R>(tree: Tree, operate: (context: ActionsContext<O, A, F>) => ActionEffect<R>): Promise<R> =>
                    Runtime(
                        Effect.gen({ self: this }, function* () {
                            const stated = yield* Effect.try({ try: () => this.#readOptions(), catch: (cause) => new Cause.UnknownError(cause) });
                            const { root } = this.projectGraphNode.data;
                            const candidates = (this.validManifestFilenames ?? []).map((name) => joinPathFragments(root, name));
                            const existing = candidates.find((file) => tree.exists(file));
                            const manifestsToUpdate = this.#initialized ? this.manifestsToUpdate.map(Struct.get('manifestPath')) : UndefinedOr.match(existing, { onUndefined: () => candidates, onDefined: (f) => [f] });
                            const manifestPath = (fallback?: string) => this.manifestsToUpdate[0]?.manifestPath ?? existing ?? (fallback === undefined ? (candidates[0] ?? '') : joinPathFragments(root, fallback));
                            return yield* operate({ actions: this, tree, options: stated, root, manifestPath, manifestsToUpdate, read: (file = manifestPath()) => Effect.flatMap(readText(tree, file), (text) => parse({ text, file })) });
                        }),
                    );

                override get validManifestFilenames(): string[] | null {
                    return Option.match(Option.fromNullishOr(Predicate.isFunction(manifests) ? manifests(this, this.#readOptions()) : manifests), { onNone: () => null, onSome: (list) => [...list] });
                }
                override init(tree: Tree) {
                    this.#initialized = true;
                    return Effect.promise(() => super.init(tree)).pipe(
                        Effect.andThen(
                            Effect.sync(() => {
                                const names = this.validManifestFilenames ?? [];
                                this.manifestsToUpdate = this.manifestsToUpdate.map((manifest) => ({ ...manifest, manifestPath: names.map((name) => join(manifest.manifestPath, relative(names[0] ?? '.', '.'), name)).find((file) => tree.exists(file)) ?? manifest.manifestPath }));
                            }),
                        ),
                        Effect.runPromise,
                    );
                }
                override validate(tree: Tree) {
                    return validate === undefined ? super.validate(tree) : super.validate(tree).then(() => this.#run(tree, validate));
                }
                override readCurrentVersionFromSourceManifest(tree: Tree) {
                    const fallback =
                        readVersion === undefined
                            ? undefined
                            : (ctx: ActionsContext<O, A, F>) =>
                                  Effect.fromOption(
                                      Option.liftPredicate(ctx.manifestPath(), (f) => f !== ''),
                                      () => new Cause.NoSuchElementError(`No manifest configured for ${ctx.actions.projectGraphNode.name}`),
                                  ).pipe(Effect.flatMap((file) => Effect.flatMap(ctx.read(file), (m) => Effect.map(readVersion(m, ctx), (currentVersion) => ({ currentVersion, manifestPath: file })))));
                    const reader = readSource ?? fallback;
                    return reader === undefined ? Promise.resolve(null) : this.#run(tree, reader);
                }
                override readCurrentVersionFromRegistry(tree: Tree, metadata: Record<string, unknown> = {}) {
                    return readRegistry === undefined ? Promise.resolve(null) : this.#run(tree, (ctx) => readRegistry(ctx, metadata));
                }
                override readDependencies(tree: Tree, projectGraph: ProjectGraph) {
                    return readDependencies === undefined ? super.readDependencies(tree, projectGraph) : this.#run(tree, (ctx) => Effect.map(readDependencies(ctx, projectGraph), (rows) => [...rows]));
                }
                override readCurrentVersionOfDependency(tree: Tree, projectGraph: ProjectGraph, dependencyProjectName: string) {
                    return readDependency === undefined ? Promise.resolve({ currentVersion: null, dependencyCollection: null }) : this.#run(tree, (ctx) => readDependency(ctx, projectGraph, dependencyProjectName));
                }
                override updateProjectVersion(tree: Tree, newVersion: string) {
                    return this.#run(
                        tree,
                        Effect.fnUntraced(function* (ctx) {
                            const edits = yield* Effect.forEach(
                                ctx.manifestsToUpdate,
                                Effect.fnUntraced(function* (file) {
                                    const current = yield* ctx.read(file);
                                    const text = writeVersion === undefined ? current.text : yield* writeVersion(current, newVersion, ctx);
                                    const actual = writeVersion === undefined || readVersion === undefined ? newVersion : yield* readVersion(yield* parse({ text, file }), ctx);
                                    yield* actual === newVersion ? Effect.void : NxError.of({ _tag: 'Mismatch', field: 'version', expected: newVersion, actual }, file);
                                    return [{ file, text }, ...(updateVersion === undefined ? [] : yield* updateVersion(current, newVersion, ctx))];
                                }),
                            );
                            return commit(tree, edits.flat());
                        }),
                    );
                }
                override updateProjectDependencies(tree: Tree, projectGraph: ProjectGraph, dependenciesToUpdate: Record<string, string>, resolveVersion?: ResolveVersionForDependency) {
                    return updateDependencies === undefined ? Promise.resolve([]) : this.#run(tree, (ctx) => Effect.map(updateDependencies(ctx, { projectGraph, dependenciesToUpdate, resolveVersion }), (edits) => commit(tree, edits)));
                }
                override calculateNewVersion(currentVersion: string | null, newVersionInput: string, newVersionInputReason: string, newVersionInputReasonData: Record<string, unknown>, preid: string) {
                    const held = DEPENDENCY_REASONS.has(newVersionInputReason) && SemVer.parse(currentVersion ?? '').pipe(Result.getSuccess, Option.exists(SemVer.isPrerelease));
                    return super.calculateNewVersion(currentVersion, held ? 'prerelease' : newVersionInput, newVersionInputReason, newVersionInputReasonData, preid);
                }
            };
        },
    {
        readText,
        preservedDependencyCollections: (setting: boolean | readonly DependencyCollection[] | undefined): ReadonlySet<DependencyCollection> =>
            new Set(
                Match.value(setting).pipe(
                    Match.when(false, Array.empty<DependencyCollection>),
                    Match.when(Predicate.or(Predicate.isBoolean, Predicate.isUndefined), () => Struct.keys(NxWorkspace.dependencyFields)),
                    Match.orElse((list) => list),
                ),
            ),
        requireStableSemver: (version: string, file: string) => decodeStableVersion(version).pipe(Effect.mapBoth({ onSuccess: SemVer.format, onFailure: NxError.from({ _tag: 'Mismatch', field: 'version', expected: 'major.minor.patch', actual: version }, file) })),
        updateLocks:
            (lockfile: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
            (cwd, { dryRun, rootVersionActionsOptions }) =>
                dryRun === true || rootVersionActionsOptions?.['skipLockFileUpdate'] === true
                    ? Promise.resolve({ changedFiles: [], deletedFiles: [] })
                    : Runtime(
                          FileSystem.FileSystem.use((fs) =>
                              Effect.promise(() => globWithWorkspaceContext(cwd, [lockfile, `**/${lockfile}`])).pipe(
                                  Effect.flatMap((locks) => Effect.filter(Array.dedupe(locks), (lock) => Effect.zipWith(fs.readFileString(join(cwd, lock)), Effect.andThen(run(argv, { cwd: dirname(join(cwd, lock)) }), fs.readFileString(join(cwd, lock))), (a, b) => a !== b))),
                                  Effect.map((changed) => ({ changedFiles: [...changed], deletedFiles: Array.empty<string>() })),
                              ),
                          ),
                      ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { versionActions };
