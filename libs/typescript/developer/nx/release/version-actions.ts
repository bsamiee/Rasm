import { dirname, join } from 'node:path';
import { joinPathFragments, type ProjectGraph, type ProjectGraphDependency, type Tree } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, Match, Option, Predicate, type Record, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';
import { type AfterAllProjectsVersioned, type ResolveVersionForDependency, VersionActions } from 'nx/release';
import type { BUMP_TYPE_REASON_TEXT } from 'nx/src/command-line/release/version/release-group-processor';
import { NxError } from '#/errors';
import { Runtime } from '#/runtime';
import { Dependencies } from '#/workspace/dependencies';

// --- [TYPES] ---------------------------------------------------------------------------

type DependencyCollection = Extract<VersionActions['finalConfigForProject']['preserveMatchingDependencyRanges'], readonly string[]>[number];

type VersionActionsConstructor = new (...args: ConstructorParameters<typeof VersionActions>) => VersionActions;

type ActionEffect<A> = Effect.Effect<A, Error | readonly Error[], Runtime['Services']>;

interface SourceContext<Options> {
    readonly actions: VersionActions;
    readonly tree: Tree;
    readonly options: Options;
    readonly root: string;
    readonly manifestPath: (fallback?: string) => string;
    readonly manifestsToUpdate: readonly string[];
}

interface Source {
    readonly text: string;
    readonly file: string;
}

interface Manifest<A> extends Source {
    readonly manifest: A;
}

interface ActionsContext<Options, A, Failure> extends SourceContext<Options> {
    readonly read: (file?: string) => Effect.Effect<Manifest<A>, Failure | Cause.NoSuchElementError, Runtime['Services']>;
    readonly confirm: (written: Source, version: string) => ActionEffect<Manifest<A>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEPENDENCY_REASONS: ReadonlySet<string> = new Set<keyof typeof BUMP_TYPE_REASON_TEXT>(['DEPENDENCY_WAS_BUMPED', 'DEPENDENCY_ACROSS_GROUPS_WAS_BUMPED', 'OTHER_PROJECT_IN_FIXED_GROUP_WAS_BUMPED_DUE_TO_DEPENDENCY']);

// --- [MODELS] --------------------------------------------------------------------------

const StableVersion = Schema.SemVerFromString.check(Schema.makeFilter((version) => !(SemVer.isPrerelease(version) || SemVer.hasBuild(version)), { expected: 'major.minor.patch' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readText = (tree: Tree, file: string) => Effect.fromOption(Option.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} does not exist`));

// --- [COMPOSITION] ---------------------------------------------------------------------

type versionActions = {
    readonly Class: VersionActionsConstructor;
    readonly DependencyCollection: DependencyCollection;
};

const versionActions = Object.assign(
    <Options, Encoded, Decoded, Failure extends Error | readonly Error[]>({
        options,
        manifests,
        decode,
        excludeManifestsFromFormatting = true,
    }: {
        readonly options: Schema.Codec<Options, Encoded>;
        readonly manifests: readonly string[] | ((actions: VersionActions, options: Options) => readonly string[] | null) | null;
        readonly decode: (source: Source, context: SourceContext<Options>) => Effect.Effect<Decoded, Failure, Runtime['Services']>;
        readonly excludeManifestsFromFormatting?: boolean;
    }) =>
        (members: {
            readonly validate?: (context: ActionsContext<Options, Decoded, Failure>) => ActionEffect<void>;
            readonly readSource?: (context: ActionsContext<Options, Decoded, Failure>) => ActionEffect<{ readonly currentVersion: string; readonly manifestPath: string } | null>;
            readonly readVersion?: (manifest: Manifest<Decoded>, context: ActionsContext<Options, Decoded, Failure>) => ActionEffect<string>;
            readonly readRegistry?: (context: ActionsContext<Options, Decoded, Failure>, metadata: Record.ReadonlyRecord<string, unknown>) => ActionEffect<{ readonly currentVersion: string | null; readonly logText: string } | null>;
            readonly updateVersion?: (context: ActionsContext<Options, Decoded, Failure>, newVersion: string) => ActionEffect<readonly string[]>;
            readonly writeVersion?: (manifest: Manifest<Decoded>, version: string, context: ActionsContext<Options, Decoded, Failure>) => ActionEffect<string>;
            readonly readDependencies?: (context: ActionsContext<Options, Decoded, Failure>, projectGraph: ProjectGraph) => ActionEffect<readonly ProjectGraphDependency[]>;
            readonly readDependency?: (context: ActionsContext<Options, Decoded, Failure>, projectGraph: ProjectGraph, dependencyProjectName: string) => ActionEffect<{ readonly currentVersion: string | null; readonly dependencyCollection: string | null }>;
            readonly updateDependencies?: (context: ActionsContext<Options, Decoded, Failure>, update: { readonly projectGraph: ProjectGraph; readonly dependenciesToUpdate: Record.ReadonlyRecord<string, string>; readonly resolveVersion: ResolveVersionForDependency | undefined }) => ActionEffect<readonly string[]>;
        }): VersionActionsConstructor => {
            const { validate, readSource, readVersion, readRegistry, updateVersion, writeVersion, readDependencies, readDependency, updateDependencies } = members;

            return class extends VersionActions {
                override readonly excludeManifestsFromFormatting = excludeManifestsFromFormatting;
                #initialized = false;

                readonly #run = <A>(tree: Tree, operate: (context: ActionsContext<Options, Decoded, Failure>) => ActionEffect<A>): Promise<A> =>
                    Runtime(
                        Schema.decodeUnknownEffect(options)(this.finalConfigForProject.versionActionsOptions ?? {}).pipe(
                            Effect.flatMap((stated) => {
                                const { root } = this.projectGraphNode.data;
                                const listed = this.validManifestFilenames ?? [];
                                const candidates = listed.map((name) => joinPathFragments(root, name));
                                const existing = candidates.find((file) => tree.exists(file));
                                const discovered = existing === undefined ? candidates : [existing];
                                const manifestsToUpdate = this.#initialized ? this.manifestsToUpdate.map(Struct.get('manifestPath')) : discovered;
                                const source: SourceContext<Options> = { actions: this, tree, options: stated, root, manifestPath: (fallback) => this.manifestsToUpdate[0]?.manifestPath ?? existing ?? (fallback === undefined ? (candidates[0] ?? '') : joinPathFragments(root, fallback)), manifestsToUpdate };
                                const context: ActionsContext<Options, Decoded, Failure> = {
                                    ...source,
                                    read: (file = source.manifestPath()) => readText(tree, file).pipe(Effect.flatMap((text) => Effect.map(decode({ text, file }, source), (manifest) => ({ text, file, manifest })))),
                                    confirm: Effect.fnUntraced(function* (written, version) {
                                        const manifest = { ...written, manifest: yield* decode(written, source) };
                                        const reader = yield* Effect.fromNullishOr(readVersion);
                                        const actual = yield* reader(manifest, context);
                                        return actual === version ? manifest : yield* NxError.of({ _tag: 'Mismatch', field: 'version', expected: version, actual }, written.file);
                                    }),
                                };
                                return operate(context);
                            }),
                        ),
                    );

                override get validManifestFilenames(): string[] | null {
                    const list = Predicate.isFunction(manifests) ? manifests(this, Schema.decodeUnknownSync(options)(this.finalConfigForProject.versionActionsOptions ?? {})) : manifests;
                    return list === null ? null : [...list];
                }

                override init(tree: Tree) {
                    this.#initialized = true;
                    return super.init(tree);
                }

                override validate(tree: Tree) {
                    return validate === undefined ? super.validate(tree) : super.validate(tree).then(() => this.#run(tree, validate));
                }

                override readCurrentVersionFromSourceManifest(tree: Tree) {
                    return readSource === undefined
                        ? UndefinedOr.match(readVersion, {
                              onUndefined: () => Promise.resolve(null),
                              onDefined: (versionReader) =>
                                  this.#run(
                                      tree,
                                      Effect.fnUntraced(function* (ctx) {
                                          const file = ctx.manifestPath();
                                          return file === ''
                                              ? yield* new Cause.NoSuchElementError(`No manifest configured for ${ctx.actions.projectGraphNode.name}`)
                                              : yield* ctx.read(file).pipe(
                                                    Effect.flatMap((manifest) => versionReader(manifest, ctx)),
                                                    Effect.map((currentVersion) => ({ currentVersion, manifestPath: file })),
                                                );
                                      }),
                                  ),
                          })
                        : this.#run(tree, readSource);
                }

                override readCurrentVersionFromRegistry(tree: Tree, metadata: Record<string, unknown> = {}) {
                    return readRegistry === undefined ? Promise.resolve(null) : this.#run(tree, (ctx) => readRegistry(ctx, metadata));
                }

                override readDependencies(tree: Tree, projectGraph: ProjectGraph) {
                    return readDependencies === undefined ? Promise.resolve([]) : this.#run(tree, (ctx) => Effect.map(readDependencies(ctx, projectGraph), (rows) => [...rows]));
                }

                override readCurrentVersionOfDependency(tree: Tree, projectGraph: ProjectGraph, dependencyProjectName: string) {
                    return readDependency === undefined ? Promise.resolve({ currentVersion: null, dependencyCollection: null }) : this.#run(tree, (ctx) => readDependency(ctx, projectGraph, dependencyProjectName));
                }

                override updateProjectVersion(tree: Tree, newVersion: string) {
                    return updateVersion === undefined
                        ? UndefinedOr.match(writeVersion, {
                              onUndefined: () => Promise.resolve([]),
                              onDefined: (writer) =>
                                  this.#run(
                                      tree,
                                      Effect.fnUntraced(function* (ctx) {
                                          const edits = yield* Effect.forEach(
                                              ctx.manifestsToUpdate,
                                              Effect.fnUntraced(function* (file) {
                                                  const manifest = yield* ctx.read(file);
                                                  return { file, text: manifest.text, updated: yield* writer(manifest, newVersion, ctx) };
                                              }),
                                          );
                                          return edits
                                              .filter(({ text, updated }) => updated !== text)
                                              .map(({ file, updated }) => {
                                                  tree.write(file, updated);
                                                  return `Updated ${file}`;
                                              });
                                      }),
                                  ),
                          })
                        : this.#run(tree, (ctx) => Effect.map(updateVersion(ctx, newVersion), (logs) => [...logs]));
                }

                override updateProjectDependencies(tree: Tree, projectGraph: ProjectGraph, dependenciesToUpdate: Record<string, string>, resolveVersion?: ResolveVersionForDependency) {
                    return updateDependencies === undefined ? Promise.resolve([]) : this.#run(tree, (ctx) => Effect.map(updateDependencies(ctx, { projectGraph, dependenciesToUpdate, resolveVersion }), (logs) => [...logs]));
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
                    Match.when(false, () => []),
                    Match.whenOr(true, undefined, () => Struct.keys(Dependencies.fields)),
                    Match.orElse((collections) => collections),
                ),
            ),
        requireStableSemver: (version: string, file: string) =>
            Schema.decodeEffect(StableVersion)(version).pipe(
                Effect.mapBoth({
                    onSuccess: SemVer.format,
                    onFailure: NxError.from({ _tag: 'Mismatch', field: 'version', expected: 'major.minor.patch', actual: version }, file),
                }),
            ),
        updateLocks:
            (lockfile: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
            (cwd, { dryRun, rootVersionActionsOptions }) =>
                dryRun === true || rootVersionActionsOptions?.['skipLockFileUpdate'] === true
                    ? Promise.resolve({ changedFiles: [], deletedFiles: [] })
                    : Runtime(
                          Effect.gen(function* () {
                              const fs = yield* FileSystem.FileSystem;
                              const found = yield* Effect.promise(() => globWithWorkspaceContext(cwd, [lockfile, `**/${lockfile}`]));
                              const changed = yield* Effect.filter(Array.dedupe(found), (lock) => Effect.zipWith(fs.readFileString(join(cwd, lock)), Effect.andThen(run(argv, { cwd: dirname(join(cwd, lock)) }), fs.readFileString(join(cwd, lock))), (before, after) => before !== after));
                              return { changedFiles: [...changed], deletedFiles: Array.empty<string>() };
                          }),
                      ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { type VersionActionsConstructor, versionActions };
