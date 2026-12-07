import { dirname, join } from 'node:path';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { joinPathFragments, type ProjectGraph, type ProjectGraphDependency, type Tree } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Match, Option, Predicate, type Record, Result, Schema, type Scope, SemVer, Struct } from 'effect';
import { type AfterAllProjectsVersioned, type ResolveVersionForDependency, VersionActions } from 'nx/release';
import type { BUMP_TYPE_REASON_TEXT } from 'nx/src/command-line/release/version/release-group-processor';
import { runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type DependencyCollection = Extract<VersionActions['finalConfigForProject']['preserveMatchingDependencyRanges'], readonly string[]>[number];

type VersionActionsConstructor = new (...args: ConstructorParameters<typeof VersionActions>) => VersionActions;

type ActionEffect<A> = Effect.Effect<A, Error | readonly Error[], NodeServices | Scope.Scope>;

interface ActionsContext<Options> {
    readonly actions: VersionActions;
    readonly tree: Tree;
    readonly options: Options;
    readonly root: string;
    readonly manifestPath: (fallback?: string) => string;
    readonly manifestsToUpdate: readonly string[];
}

interface VersionActionsSpec<Options> {
    readonly manifests: readonly string[] | ((actions: VersionActions, options: Options) => readonly string[] | null) | null;
    readonly excludeManifestsFromFormatting?: boolean;
    readonly validate?: (context: ActionsContext<Options>) => ActionEffect<void>;
    readonly readSource?: (context: ActionsContext<Options>) => ActionEffect<{ readonly currentVersion: string; readonly manifestPath: string } | null>;
    readonly readVersion?: (manifest: { readonly text: string; readonly file: string }, context: ActionsContext<Options>) => ActionEffect<string>;
    readonly readRegistry?: (context: ActionsContext<Options>, metadata: Record.ReadonlyRecord<string, unknown>) => ActionEffect<{ readonly currentVersion: string | null; readonly logText: string } | null>;
    readonly updateVersion?: (context: ActionsContext<Options>, newVersion: string) => ActionEffect<readonly string[]>;
    readonly writeVersion?: (manifest: { readonly text: string; readonly file: string }, version: string, context: ActionsContext<Options>) => ActionEffect<string>;
    readonly readDependencies?: (context: ActionsContext<Options>, projectGraph: ProjectGraph) => ActionEffect<readonly ProjectGraphDependency[]>;
    readonly readDependency?: (context: ActionsContext<Options>, projectGraph: ProjectGraph, dependencyProjectName: string) => ActionEffect<{ readonly currentVersion: string | null; readonly dependencyCollection: string | null }>;
    readonly updateDependencies?: (context: ActionsContext<Options>, update: { readonly projectGraph: ProjectGraph; readonly dependenciesToUpdate: Record.ReadonlyRecord<string, string>; readonly resolveVersion: ResolveVersionForDependency | undefined }) => ActionEffect<readonly string[]>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALL_DEPENDENCY_COLLECTIONS: readonly DependencyCollection[] = ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'];
const DEPENDENCY_REASONS: ReadonlySet<string> = new Set<keyof typeof BUMP_TYPE_REASON_TEXT>(['DEPENDENCY_WAS_BUMPED', 'DEPENDENCY_ACROSS_GROUPS_WAS_BUMPED', 'OTHER_PROJECT_IN_FIXED_GROUP_WAS_BUMPED_DUE_TO_DEPENDENCY']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readText = (tree: Tree, file: string) => Effect.fromOption(Option.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} does not exist`));

const detectJsonFormatting = (text: string) => {
    const eol = text.includes('\r\n') ? '\r\n' : '\n';
    return Option.fromUndefinedOr(/^(?<indent>[ \t]+)"/mu.exec(text)?.groups?.['indent'] ?? /^[ \t]+(?=\S)/mu.exec(text)?.[0]).pipe(
        Option.match({
            onNone: () => ({ insertSpaces: true, tabSize: 4, eol }),
            onSome: (indent) => (indent.startsWith('\t') ? { insertSpaces: false, tabSize: 1, eol } : { insertSpaces: true, tabSize: indent.length, eol }),
        }),
    );
};

const preservedDependencyCollections = (setting: boolean | readonly DependencyCollection[] | undefined): ReadonlySet<DependencyCollection> =>
    new Set(
        Match.value(setting).pipe(
            Match.when(false, () => []),
            Match.whenOr(true, undefined, () => ALL_DEPENDENCY_COLLECTIONS),
            Match.orElse((collections) => collections),
        ),
    );

const requireStableSemver = (version: string, file: string) =>
    Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapBoth({
            onSuccess: SemVer.format,
            onFailure: (cause) => new Cause.UnknownError(cause, `${file} takes a major.minor.patch version alone, not ${version}`),
        }),
    );

const updateLocks =
    (lockfile: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
    (cwd, { dryRun, rootVersionActionsOptions }) =>
        dryRun === true || rootVersionActionsOptions?.['skipLockFileUpdate'] === true
            ? Promise.resolve({ changedFiles: [], deletedFiles: [] })
            : runtime(
                  Effect.gen(function* () {
                      const fs = yield* FileSystem.FileSystem;
                      const found = yield* Effect.promise(() => globWithWorkspaceContext(cwd, [lockfile, `**/${lockfile}`]));
                      const changed = yield* Effect.filter(Array.dedupe(found), (lock) => Effect.zipWith(fs.readFileString(join(cwd, lock)), Effect.andThen(run(argv, { cwd: dirname(join(cwd, lock)) }), fs.readFileString(join(cwd, lock))), (before, after) => before !== after));
                      return { changedFiles: [...changed], deletedFiles: Array.empty<string>() };
                  }),
              );

const asRecord = (raw: unknown): Record<string, unknown> => (Predicate.isObject(raw) ? raw : {});

const buildVersionActions = <Options>(spec: VersionActionsSpec<Options>, decode: { readonly sync: (raw: unknown) => Options; readonly effect: (raw: unknown) => Effect.Effect<Options, Error> }): VersionActionsConstructor => {
    const { manifests, excludeManifestsFromFormatting = true, validate, readSource, readVersion, readRegistry, updateVersion, writeVersion, readDependencies, readDependency, updateDependencies } = spec;

    return class extends VersionActions {
        override readonly excludeManifestsFromFormatting = excludeManifestsFromFormatting;
        #initialized = false;

        readonly #run = <A>(tree: Tree, operate: (context: ActionsContext<Options>) => ActionEffect<A>): Promise<A> =>
            runtime(
                decode.effect(this.finalConfigForProject.versionActionsOptions).pipe(
                    Effect.flatMap((options) => {
                        const { root } = this.projectGraphNode.data;
                        const listed = this.validManifestFilenames ?? [];
                        const candidates = listed.map((name) => joinPathFragments(root, name));
                        const existing = candidates.find((file) => tree.exists(file));
                        const discovered = existing === undefined ? candidates : [existing];
                        const manifestsToUpdate = this.#initialized ? this.manifestsToUpdate.map(Struct.get('manifestPath')) : discovered;
                        return operate({ actions: this, tree, options, root, manifestPath: (fallback) => this.manifestsToUpdate[0]?.manifestPath ?? existing ?? (fallback === undefined ? (candidates[0] ?? '') : joinPathFragments(root, fallback)), manifestsToUpdate });
                    }),
                ),
            );

        override get validManifestFilenames(): string[] | null {
            const list = Predicate.isFunction(manifests) ? manifests(this, decode.sync(this.finalConfigForProject.versionActionsOptions)) : manifests;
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
                ? Option.match(Option.fromUndefinedOr(readVersion), {
                      onNone: () => Promise.resolve(null),
                      onSome: (versionReader) =>
                          this.#run(
                              tree,
                              Effect.fnUntraced(function* (ctx) {
                                  const file = ctx.manifestPath();
                                  return file === ''
                                      ? yield* new Cause.NoSuchElementError(`No manifest configured for ${ctx.actions.projectGraphNode.name}`)
                                      : yield* readText(tree, file).pipe(
                                            Effect.flatMap((text) => versionReader({ text, file }, ctx)),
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
                ? Option.match(Option.fromUndefinedOr(writeVersion), {
                      onNone: () => Promise.resolve([]),
                      onSome: (writer) =>
                          this.#run(
                              tree,
                              Effect.fnUntraced(function* (ctx) {
                                  const edits = yield* Effect.forEach(
                                      ctx.manifestsToUpdate,
                                      Effect.fnUntraced(function* (file) {
                                          const text = yield* readText(tree, file);
                                          return { file, text, updated: yield* writer({ text, file }, newVersion, ctx) };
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
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function createVersionActions<Options>(spec: VersionActionsSpec<Options> & { readonly options: Schema.Decoder<Options> }): VersionActionsConstructor;
function createVersionActions(spec: VersionActionsSpec<Record<string, unknown>> & { readonly options?: undefined }): VersionActionsConstructor;
function createVersionActions<Options>(spec: (VersionActionsSpec<Options> & { readonly options: Schema.Decoder<Options> }) | (VersionActionsSpec<Record<string, unknown>> & { readonly options?: undefined })): VersionActionsConstructor {
    return spec.options === undefined
        ? buildVersionActions(spec, { sync: asRecord, effect: (raw) => Effect.succeed(asRecord(raw)) })
        : buildVersionActions(spec, {
              sync: (raw) => Result.getOrThrow(Schema.decodeResult(spec.options)(raw ?? {})),
              effect: (raw) => Schema.decodeEffect(spec.options)(raw ?? {}),
          });
}

type versionActions = {
    readonly Class: VersionActionsConstructor;
    readonly DependencyCollection: DependencyCollection;
};

const versionActions = Object.assign(createVersionActions, {
    readText,
    detectJsonFormatting,
    preservedDependencyCollections,
    requireStableSemver,
    updateLocks,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { versionActions };
