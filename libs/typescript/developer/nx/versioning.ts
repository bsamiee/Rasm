import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { joinPathFragments, type ProjectGraph, type ProjectGraphProjectNode, readCachedProjectGraph, readJsonFile, type Tree } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { Array, DateTime, Effect, FileSystem, Option, Order, Predicate, Record, Schema, type Scope, SemVer, Struct } from 'effect';
import { type AfterAllProjectsVersioned, VersionActions } from 'nx/release';
import { run, spawn } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Read<A> = Effect.Effect<A, Error, NodeServices | Scope.Scope>;
type Source = Effect.Success<ReturnType<typeof open>>;
interface Ecosystem {
    readonly manifest?: string;
    readonly lock?: Array.NonEmptyReadonlyArray<string>;
    readonly validate?: (source: Source) => Read<void>;
    readonly read: (source: Source) => Read<{ readonly currentVersion: string; readonly manifestPath?: string }>;
    readonly write: (source: Source, version: string) => Read<Readonly<Record<string, string>>>;
    readonly readRegistry?: (actions: VersionActions, tree: Tree) => Read<Awaited<ReturnType<VersionActions['readCurrentVersionFromRegistry']>>>;
    readonly readRequirement?: (source: Source, dependency: ProjectGraphProjectNode) => Read<Option.Option<Awaited<ReturnType<VersionActions['readCurrentVersionOfDependency']>>>>;
    readonly writeRequirements?: (source: Source, versions: ReadonlyMap<ProjectGraphProjectNode, string>) => Read<Readonly<Record<string, string>>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/u;

// --- [MODELS] --------------------------------------------------------------------------

const ManifestOptions = Schema.Struct({ manifest: Schema.String }).annotate({ description: 'The versionActionsOptions of a project whose version one manifest file states, relative to the project root' });
const LockOptions = Schema.Struct({ lock: Schema.String, workspace: Schema.optionalKey(Schema.String) }).annotate({ description: "The versionActionsOptions naming a project's lock and the manifest of the workspace its lock command runs beside, the lock's own folder where absent" });
const RootOptions = Schema.Struct({ skipLockFileUpdate: Schema.optionalKey(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = (actions: VersionActions, tree: Tree, file: string) => Effect.map(Effect.fromNullishOr(tree.read(file, 'utf-8')), (text) => ({ actions, tree, file, text }));

const openOwn = (actions: VersionActions, tree: Tree) => Effect.flatMap(Effect.fromNullishOr(actions.validManifestFilenames?.[0]), (manifest) => open(actions, tree, joinPathFragments(actions.projectGraphNode.data.root, manifest)));

const findRequirement = ({ readRequirement }: Ecosystem, source: ReturnType<typeof open>, node: ProjectGraphProjectNode | undefined) => {
    const read = Option.zipWith(Option.fromUndefinedOr(readRequirement), Option.fromUndefinedOr(node), (find, dependency) => Effect.flatMap(source, (own) => find(own, dependency)));
    return Effect.map(Effect.transposeOption(read), Option.flatten);
};

const writeManifests = (actions: VersionActions, tree: Tree, write: (source: Source) => Read<Readonly<Record<string, string>>>) =>
    run(
        Effect.forEach(actions.manifestsToUpdate, ({ manifestPath }) => Effect.flatMap(open(actions, tree, manifestPath), write)).pipe(
            Effect.map((written) =>
                written.flatMap(Record.toEntries).map(([file, text]) => {
                    tree.write(file, text);
                    return `Wrote ${file}`;
                }),
            ),
        ),
    );

const versionActions = (module: string, ecosystem: Ecosystem) =>
    class extends VersionActions {
        static readonly afterAllProjectsVersioned: AfterAllProjectsVersioned = (cwd, { dryRun, rootVersionActionsOptions }) =>
            run(
                Effect.gen(function* () {
                    const [fs, owner, { skipLockFileUpdate }] = yield* Effect.all([FileSystem.FileSystem, Effect.fromNullishOr(findPackageJSON(module)), Schema.decodeEffect(RootOptions)(rootVersionActionsOptions ?? {})]);
                    const actions = `${readJsonFile<PackageJson>(owner).name}/release/version-actions`;
                    const nodes = dryRun === true || skipLockFileUpdate === true ? [] : Object.values((yield* Effect.sync(readCachedProjectGraph)).nodes).filter(({ data }) => data.release?.version?.versionActions === actions);
                    const locks = Array.filterMap(nodes, ({ data }) => Schema.decodeUnknownResult(LockOptions)(data.release?.version?.versionActionsOptions));
                    const pairs = Array.cartesian(Array.fromNullishOr(ecosystem.lock), Record.values(Record.fromIterableBy(locks, Struct.get('lock'))));
                    const changed = yield* Effect.filter(pairs, ([argv, { lock, workspace = lock }]) => Effect.zipWith(fs.readFileString(join(cwd, lock)), Effect.andThen(spawn(argv, { cwd: join(cwd, dirname(workspace)) }), fs.readFileString(join(cwd, lock))), (before, after) => before !== after));
                    return { changedFiles: changed.map(([, { lock }]) => lock), deletedFiles: [] };
                }),
            );

        override readonly excludeManifestsFromFormatting = true;

        override get validManifestFilenames(): string[] {
            return ecosystem.manifest === undefined ? Option.toArray(Option.map(Schema.decodeUnknownOption(ManifestOptions)(this.finalConfigForProject.versionActionsOptions), Struct.get('manifest'))) : [ecosystem.manifest];
        }

        override validate(tree: Tree): Promise<void> {
            return super.validate(tree).then(() => run(Effect.forEach(this.manifestsToUpdate, ({ manifestPath }) => Effect.flatMap(open(this, tree, manifestPath), ecosystem.validate ?? (() => Effect.void)), { discard: true })));
        }

        readCurrentVersionFromSourceManifest(tree: Tree) {
            return run(Effect.flatMap(openOwn(this, tree), (source) => Effect.map(ecosystem.read(source), (found) => ({ manifestPath: source.file, ...found }))));
        }

        readCurrentVersionFromRegistry(tree: Tree) {
            return run(ecosystem.readRegistry?.(this, tree) ?? Effect.succeed(null));
        }

        override readDependencies(tree: Tree, graph: ProjectGraph): ReturnType<VersionActions['readDependencies']> {
            const required = Effect.filter(graph.dependencies[this.projectGraphNode.name] ?? [], ({ target }) => Effect.map(findRequirement(ecosystem, openOwn(this, tree), graph.nodes[target]), Option.isSome));
            return ecosystem.readRequirement === undefined ? super.readDependencies(tree, graph) : run(required);
        }

        readCurrentVersionOfDependency(tree: Tree, { nodes }: ProjectGraph, dependency: string) {
            return run(
                Effect.map(
                    findRequirement(ecosystem, openOwn(this, tree), nodes[dependency]),
                    Option.getOrElse(() => ({ currentVersion: null, dependencyCollection: null })),
                ),
            );
        }

        updateProjectVersion(tree: Tree, version: string) {
            return writeManifests(this, tree, (source) => ecosystem.write(source, version));
        }

        updateProjectDependencies(tree: Tree, { nodes }: ProjectGraph, dependencies: Record<string, string>) {
            const versions = new Map(Record.collect(dependencies, (name, version) => Array.fromNullishOr(nodes[name]).map((node) => [node, version] as const)).flat());
            return writeManifests(this, tree, (source) => ecosystem.writeRequirements?.(source, versions) ?? Effect.succeed({}));
        }
    };

const newest = <A extends { readonly version: SemVer.SemVer; readonly published?: DateTime.Utc | undefined }>(current: SemVer.SemVer, releases: readonly A[]): Option.Option<A> => {
    const since = Option.flatMapNullishOr(
        Array.findFirst(releases, ({ version }) => SemVer.equals(version, current)),
        ({ published }) => published,
    );
    const dated = (published: DateTime.Utc | undefined) => Option.match(Option.all([since, Option.fromUndefinedOr(published)]), { onNone: () => true, onSome: ([at, held]) => DateTime.isGreaterThanOrEqualTo(held, at) });
    const counted = releases.filter(({ version, published }) => SemVer.isGreaterThan(version, current) && (!SemVer.isPrerelease(version) || (!version.prerelease.some((id) => Predicate.isString(id) && COMMIT.test(id)) && dated(published))));
    return Option.map(Option.liftPredicate(counted, Array.isReadonlyArrayNonEmpty<A>), Array.max(Order.mapInput(SemVer.Order, ({ version }: A) => version)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { newest, versionActions };
