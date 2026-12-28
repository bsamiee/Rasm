import { join, relative } from 'node:path';
import { joinPathFragments, type ProjectGraph, type Tree } from '@nx/devkit';
import type { PackageJsonDependencySection } from '@nx/devkit/internal';
import { Array, Cause, Effect, flow, Function, Option, Predicate, Record, Result, Schema, SemVer, Struct } from 'effect';
import { type ResolveVersionForDependency, VersionActions } from 'nx/release';
import { GithubRemoteReleaseClient } from 'nx/src/command-line/release/utils/remote-release-clients/github';
import { ReleaseVersion } from 'nx/src/command-line/release/utils/shared';
import type { BUMP_TYPE_REASON_TEXT } from 'nx/src/command-line/release/version/release-group-processor';
import { NxError } from '#/errors';
import { NxRuntime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const DEPENDENCY_REASONS: ReadonlySet<string> = new Set(['DEPENDENCY_WAS_BUMPED', 'DEPENDENCY_ACROSS_GROUPS_WAS_BUMPED', 'OTHER_PROJECT_IN_FIXED_GROUP_WAS_BUMPED_DUE_TO_DEPENDENCY'] satisfies (keyof typeof BUMP_TYPE_REASON_TEXT)[]);

// --- [TYPES] ---------------------------------------------------------------------------

type Answer<A> = A | Effect.Effect<A, Error | readonly Error[], NxRuntime['Services']>;
type Edit = { readonly file: string; readonly text: string };
type Manifest<A> = Edit & { readonly manifest: A };
type Release<O, A> = {
    readonly actions: VersionActions;
    readonly tree: Tree;
    readonly options: O;
    readonly root: string;
    readonly preserved: ReadonlySet<PackageJsonDependencySection>;
    readonly read: (file?: string) => Effect.Effect<Manifest<A>, Cause.NoSuchElementError | NxError, NxRuntime['Services']>;
    readonly readText: (file: string) => Effect.Effect<string, Cause.NoSuchElementError>;
    readonly tag: (version: string) => string;
    readonly assetUrl: (version: string, asset: string) => Effect.Effect<string, NxError>;
    readonly outsideRange: (range: { readonly collection: string; readonly current: string; readonly version: string }, file: string) => NxError;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const isNxError = Schema.is(NxError);
const decodePacks = Schema.decodeUnknownSync(Schema.Struct({ packs: NxWorkspace.listOf(Schema.NonEmptyString) }));
const settle = <A>(answer: Answer<A>) => (Effect.isEffect(answer) ? answer : Effect.succeed(answer));
const parsesTo = (version: string | null, holds: (parsed: SemVer.SemVer) => boolean) => SemVer.parse(version ?? '').pipe(Result.getSuccess, Option.exists(holds));
const commit = (tree: Tree, edits: readonly Edit[]) =>
    edits
        .filter(({ file, text }) => tree.read(file, 'utf-8') !== text)
        .map(({ file, text }) => {
            tree.write(file, text);
            return `Updated ${file}`;
        });

const versionActions = <O, E, A>({
    options,
    manifests,
    manifest: manifestReader,
    stable = false,
}: {
    readonly options: Schema.Codec<O, E>;
    readonly manifests: readonly string[] | ((options: O, actions: VersionActions) => readonly string[]);
    readonly manifest: Schema.Decoder<A, NxRuntime['Services']> | ((source: Edit) => Effect.Effect<A, Error | readonly Error[], NxRuntime['Services']>);
    readonly stable?: boolean | undefined;
}) => {
    const decodeOptions = Schema.decodeUnknownSync(options);
    const decode = Schema.isSchema(manifestReader) ? ({ file, text }: Edit) => NxWorkspace.decode<typeof manifestReader, unknown>(manifestReader, file)(text) : manifestReader;
    const parsed = new Map<string, Manifest<A>>();
    const parse = (edit: Edit): Effect.Effect<Manifest<A>, NxError, NxRuntime['Services']> => {
        const cached = parsed.get(edit.file);
        return cached?.text === edit.text
            ? Effect.succeed(cached)
            : decode(edit).pipe(
                  Effect.mapBoth({ onFailure: (cause) => (isNxError(cause) ? cause : NxError.undecodable(edit.file)(cause)), onSuccess: (manifest) => ({ ...edit, manifest }) }),
                  Effect.tap((read) => Effect.sync(() => parsed.set(edit.file, read))),
              );
    };
    return ({
        validate,
        readVersion,
        readRegistry,
        writeVersion,
        updateVersion,
        readDependency,
        updateDependencies,
    }: {
        readonly validate?: (release: Release<O, A>) => Answer<void>;
        readonly readVersion?: (release: Manifest<A> & Release<O, A>) => Answer<string | { readonly currentVersion: string; readonly manifestPath: string }>;
        readonly readRegistry?: (release: Release<O, A>, metadata: Record.ReadonlyRecord<string, unknown>) => Answer<{ readonly logText: string; readonly currentVersion: string | null } | { readonly logText: string; readonly versions: readonly string[] } | null>;
        readonly writeVersion?: (release: Manifest<A> & Release<O, A>, version: string) => Answer<string>;
        readonly updateVersion?: (release: Manifest<A> & Release<O, A>, version: string) => Answer<readonly Edit[]>;
        readonly readDependency?: (release: Release<O, A>, graph: ProjectGraph, name: string) => Answer<Option.Option<{ readonly currentVersion: string | null; readonly dependencyCollection: string | null }>>;
        readonly updateDependencies?: (release: Manifest<A> & Release<O, A>, update: { readonly graph: ProjectGraph; readonly versions: Record.ReadonlyRecord<string, string>; readonly resolveVersion: ResolveVersionForDependency | undefined }) => Answer<readonly Edit[]>;
    }): new (...args: ConstructorParameters<typeof VersionActions>) => VersionActions =>
        class extends VersionActions {
            readonly #options = decodeOptions(this.finalConfigForProject.versionActionsOptions ?? {});
            readonly #packs = new Set(decodePacks(this.finalConfigForProject.versionActionsOptions ?? {}).packs);
            override readonly excludeManifestsFromFormatting = true;
            override readonly validManifestFilenames: string[] = [...(Predicate.isFunction(manifests) ? manifests(this.#options, this) : manifests)];

            #release(tree: Tree): Release<O, A> {
                const { changelog, name: releaseGroupName, releaseTag } = this.releaseGroup;
                const { name, data } = this.projectGraphNode;
                const { preserveMatchingDependencyRanges = true } = this.finalConfigForProject;
                const tag = (version: string) => new ReleaseVersion({ version, releaseTagPattern: releaseTag.pattern, projectName: name, releaseGroupName }).gitTag;
                const readText = (file: string) => Effect.fromOption(Option.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} does not exist`));
                return {
                    actions: this,
                    tree,
                    options: this.#options,
                    root: data.root,
                    preserved: new Set(Predicate.isBoolean(preserveMatchingDependencyRanges) ? Struct.keys(NxWorkspace.dependencyFields).filter(() => preserveMatchingDependencyRanges) : preserveMatchingDependencyRanges),
                    readText,
                    tag,
                    outsideRange: ({ collection, current, version }, file) => NxError.of({ _tag: 'Refused', detail: `"preserveMatchingDependencyRanges" is enabled for "${collection}" and the new version "${version}" is outside the current range "${current}". Update the range before releasing.` }, file),
                    read: (file = this.manifestsToUpdate[0]?.manifestPath ?? joinPathFragments(data.root, this.validManifestFilenames[0] ?? '')) => Effect.flatMap(readText(file), (text) => parse({ file, text })),
                    assetUrl: (version, asset) => {
                        const created = changelog !== false && Predicate.isObject(changelog.createRelease) && changelog.createRelease;
                        return Effect.fromNullishOr(GithubRemoteReleaseClient.resolveRepoData(created)).pipe(
                            Effect.mapBoth({ onFailure: NxError.from({ _tag: 'Missing', expected: 'GitHub repository of the origin remote' }, name), onSuccess: ({ hostname, slug }) => `https://${hostname}/${slug}/releases/download/${[...tag(version).split('/'), asset].map(encodeURIComponent).join('/')}` }),
                        );
                    },
                };
            }
            #open(tree: Tree, file?: string) {
                const release = this.#release(tree);
                return Effect.map(release.read(file), (source) => ({ ...release, ...source }));
            }
            #edit(tree: Tree, change: (release: Manifest<A> & Release<O, A>) => Effect.Effect<readonly Edit[], Error | readonly Error[], NxRuntime['Services']>) {
                return NxRuntime(
                    Effect.map(
                        Effect.forEach(this.manifestsToUpdate, ({ manifestPath }) => Effect.flatMap(this.#open(tree, manifestPath), change)),
                        (edits) => commit(tree, edits.flat()),
                    ),
                );
            }

            // --- [LIFECYCLE]

            override init(tree: Tree) {
                const [first = '.'] = this.validManifestFilenames;
                const locate = (folder: string) => this.validManifestFilenames.map((name) => join(folder, relative(first, '.'), name)).find((file) => tree.exists(file)) ?? folder;
                return Effect.promise(() => super.init(tree)).pipe(
                    Effect.andThen(
                        Effect.sync(() => {
                            this.manifestsToUpdate = this.manifestsToUpdate.map((manifest) => ({ ...manifest, manifestPath: locate(manifest.manifestPath) }));
                        }),
                    ),
                    Effect.runPromise,
                );
            }
            override validate(tree: Tree) {
                return super.validate(tree).then(() => (validate === undefined ? undefined : NxRuntime(settle(validate(this.#release(tree))))));
            }

            // --- [VERSION]

            override readCurrentVersionFromSourceManifest(tree: Tree) {
                return readVersion === undefined ? Promise.resolve(null) : NxRuntime(Effect.flatMap(this.#open(tree), (release) => Effect.map(settle(readVersion(release)), (version) => (Predicate.isString(version) ? { currentVersion: version, manifestPath: release.file } : version))));
            }
            override readCurrentVersionFromRegistry(tree: Tree, metadata: Record<string, unknown> = {}) {
                return NxRuntime(
                    Effect.map(settle(readRegistry?.(this.#release(tree), metadata) ?? null), (registryVersion) =>
                        registryVersion !== null && 'versions' in registryVersion ? { currentVersion: Array.match(Array.filterMap(registryVersion.versions, SemVer.parse), { onEmpty: () => null, onNonEmpty: flow(Array.max(SemVer.Order), SemVer.format) }), logText: registryVersion.logText } : registryVersion,
                    ),
                );
            }
            override calculateNewVersion(currentVersion: string | null, newVersionInput: string, reason: string, reasonData: Record<string, unknown>, preid: string) {
                return super.calculateNewVersion(currentVersion, DEPENDENCY_REASONS.has(reason) && parsesTo(currentVersion, SemVer.isPrerelease) ? 'prerelease' : newVersionInput, reason, reasonData, preid);
            }
            override updateProjectVersion(tree: Tree, version: string) {
                return this.#edit(
                    tree,
                    Effect.fnUntraced(function* (release) {
                        const { file } = release;
                        const refuse = (expected: string, actual: string) => (expected === actual ? Effect.void : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'version', expected, actual }, file)));
                        yield* refuse(stable && !parsesTo(version, Predicate.not(Predicate.or(SemVer.isPrerelease, SemVer.hasBuild))) ? 'major.minor.patch' : version, version);
                        const versionEdits = writeVersion === undefined ? [] : [{ file, text: yield* settle(writeVersion(release, version)) }];
                        const edits = [...versionEdits, ...(yield* settle(updateVersion?.(release, version) ?? []))];
                        const own = edits.find((edit) => edit.file === file);
                        const read = own === undefined || readVersion === undefined ? version : yield* Effect.flatMap(parse(own), (source) => settle(readVersion({ ...release, ...source })));
                        yield* refuse(version, Predicate.isString(read) ? read : read.currentVersion);
                        return edits;
                    }),
                );
            }

            // --- [DEPENDENCIES]

            override readDependencies(tree: Tree, graph: ProjectGraph) {
                const release = this.#release(tree);
                const edges = graph.dependencies[this.projectGraphNode.name] ?? [];
                const listed = readDependency === undefined ? super.readDependencies(tree, graph) : NxRuntime(Effect.filter(edges, ({ target }) => Effect.match(settle(readDependency(release, graph, target)), { onFailure: Function.constTrue, onSuccess: Option.isSome }), { concurrency: 'unbounded' }));
                return this.#packs.size === 0 ? listed : listed.then((dependencies) => Array.dedupeWith([...dependencies, ...edges.filter(({ target }) => this.#packs.has(target))], (left, right) => left.target === right.target));
            }
            override readCurrentVersionOfDependency(tree: Tree, graph: ProjectGraph, name: string) {
                return NxRuntime(
                    Effect.map(
                        settle(readDependency?.(this.#release(tree), graph, name) ?? Option.none()),
                        Option.getOrElse(() => ({ currentVersion: null, dependencyCollection: null })),
                    ),
                );
            }
            override updateProjectDependencies(tree: Tree, graph: ProjectGraph, versions: Record<string, string>, resolveVersion?: ResolveVersionForDependency) {
                return updateDependencies === undefined || Record.isEmptyRecord(versions) ? Promise.resolve([]) : this.#edit(tree, (release) => settle(updateDependencies(release, { graph, versions, resolveVersion })));
            }
        };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { versionActions };
