import { dirname, join } from 'node:path';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { joinPathFragments, readCachedProjectGraph, type Tree } from '@nx/devkit';
import { Array, DateTime, Effect, FileSystem, Option, Order, Predicate, Schema, SemVer, Struct } from 'effect';
import { type AfterAllProjectsVersioned, VersionActions } from 'nx/release';
import { run, spawned } from '#/runtime';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/u;

// --- [MODELS] --------------------------------------------------------------------------

const ManifestOptions = Schema.Struct({ manifest: Schema.String }).annotate({ description: 'The versionActionsOptions of a project whose version one manifest file states, relative to the project root' });
const LockOptions = Schema.Struct({ lock: Schema.String, workspace: Schema.optionalKey(Schema.String) }).annotate({ description: "The versionActionsOptions naming a project's lock and the manifest of the workspace its lock command runs beside, the lock's own folder where absent" });
const RootOptions = Schema.Struct({ skipLockFileUpdate: Schema.optionalKey(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const versionActions = <E>({ read, write, manifest }: { readonly read: (text: string, file: string) => Effect.Effect<string, E, NodeServices>; readonly write: (text: string, version: string, file: string) => Effect.Effect<string, E, NodeServices>; readonly manifest?: string }) =>
    class extends VersionActions {
        override readonly excludeManifestsFromFormatting = true;

        override get validManifestFilenames(): string[] {
            return manifest === undefined ? Option.toArray(Option.map(Schema.decodeUnknownOption(ManifestOptions)(this.finalConfigForProject.versionActionsOptions), Struct.get('manifest'))) : [manifest];
        }

        readCurrentVersionFromSourceManifest(tree: Tree) {
            return run(
                Effect.gen({ self: this }, function* () {
                    const manifestPath = joinPathFragments(this.projectGraphNode.data.root, yield* Effect.fromOption(Array.head(this.validManifestFilenames)));
                    const text = yield* Effect.fromNullishOr(tree.read(manifestPath, 'utf-8'));
                    return { currentVersion: yield* read(text, manifestPath), manifestPath };
                }),
            );
        }

        override readCurrentVersionFromRegistry(..._: Parameters<VersionActions['readCurrentVersionFromRegistry']>): ReturnType<VersionActions['readCurrentVersionFromRegistry']> {
            return Promise.resolve(null);
        }

        override readCurrentVersionOfDependency(..._: Parameters<VersionActions['readCurrentVersionOfDependency']>): ReturnType<VersionActions['readCurrentVersionOfDependency']> {
            return Promise.resolve({ currentVersion: null, dependencyCollection: null });
        }

        updateProjectVersion(tree: Tree, version: string) {
            const update = Effect.fnUntraced(function* ({ manifestPath }: VersionActions['manifestsToUpdate'][number]) {
                const text = yield* Effect.fromNullishOr(tree.read(manifestPath, 'utf-8'));
                tree.write(manifestPath, yield* write(text, version, manifestPath));
                return `New version ${version} written to manifest: ${manifestPath}`;
            });
            return run(Effect.forEach(this.manifestsToUpdate, update));
        }

        override updateProjectDependencies(..._: Parameters<VersionActions['updateProjectDependencies']>): ReturnType<VersionActions['updateProjectDependencies']> {
            return Promise.resolve([]);
        }
    };

const updateLockFiles =
    (actions: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
    (cwd, { dryRun, rootVersionActionsOptions }) =>
        run(
            Effect.gen(function* () {
                const [fs, { skipLockFileUpdate }] = yield* Effect.all([FileSystem.FileSystem, Schema.decodeEffect(RootOptions)(rootVersionActionsOptions ?? {})]);
                const nodes = dryRun === true || skipLockFileUpdate === true ? [] : Object.values((yield* Effect.sync(readCachedProjectGraph)).nodes).filter(({ data }) => data.release?.version?.versionActions === actions);
                const locks = Array.dedupeWith(
                    Array.filterMap(nodes, ({ data }) => Schema.decodeUnknownResult(LockOptions)(data.release?.version?.versionActionsOptions)),
                    (left: typeof LockOptions.Type, right: typeof LockOptions.Type) => left.lock === right.lock,
                );
                const changed = yield* Effect.filter(locks, ({ lock, workspace = lock }) => Effect.zipWith(fs.readFileString(join(cwd, lock)), Effect.andThen(spawned(argv, { cwd: join(cwd, dirname(workspace)) }), fs.readFileString(join(cwd, lock))), (before, after) => before !== after));
                return { changedFiles: changed.map(Struct.get('lock')), deletedFiles: [] };
            }),
        );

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

export { newest, updateLockFiles, versionActions };
