import { dirname, join } from 'node:path';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { readCachedProjectGraph, type Tree } from '@nx/devkit';
import { Array, Cause, DateTime, Effect, FileSystem, Option, Order, Predicate, Schema, SemVer, Struct } from 'effect';
import { type AfterAllProjectsVersioned, VersionActions } from 'nx/release';
import { run, spawned } from '#/runtime';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Manifested = Schema.Struct({ manifest: Schema.String }).annotate({ description: 'The versionActionsOptions of a project whose version one manifest file states, relative to the project root' });
const Locked = Schema.Struct({ lock: Schema.String, workspace: Schema.optionalKey(Schema.String) }).annotate({ description: "The versionActionsOptions naming a project's lock and the manifest of the workspace its lock command runs beside, the lock's own folder where absent" });
const Unlocked = Schema.Struct({ skipLockFileUpdate: Schema.optionalKey(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texted = (tree: Tree, file: string) => Effect.mapError(Effect.fromNullishOr(tree.read(file, 'utf-8')), () => new Cause.NoSuchElementError(`${file} is absent from the tree nx release versions`));

const versionActions = <E>({ read, write, manifest }: { readonly read: (text: string, file: string) => Effect.Effect<string, E, NodeServices>; readonly write: (text: string, version: string, file: string) => Effect.Effect<string, E, NodeServices>; readonly manifest?: string }) =>
    class extends VersionActions {
        override readonly excludeManifestsFromFormatting = true;

        override get validManifestFilenames(): string[] {
            return manifest === undefined ? Option.toArray(Option.map(Schema.decodeUnknownOption(Manifested)(this.finalConfigForProject.versionActionsOptions), Struct.get('manifest'))) : [manifest];
        }

        readCurrentVersionFromSourceManifest(tree: Tree) {
            const located = Effect.fromOption(Array.head(this.manifestsToUpdate), () => new Cause.NoSuchElementError(`${this.projectGraphNode.name} names no manifest in its versionActionsOptions`));
            return run(
                Effect.flatMap(located, ({ manifestPath }) =>
                    Effect.map(
                        Effect.flatMap(texted(tree, manifestPath), (text) => read(text, manifestPath)),
                        (currentVersion) => ({ currentVersion, manifestPath }),
                    ),
                ),
            );
        }

        override readCurrentVersionFromRegistry(..._: Parameters<VersionActions['readCurrentVersionFromRegistry']>): ReturnType<VersionActions['readCurrentVersionFromRegistry']> {
            return Promise.resolve(null);
        }

        override readCurrentVersionOfDependency() {
            return Promise.resolve({ currentVersion: null, dependencyCollection: null });
        }

        updateProjectVersion(tree: Tree, version: string) {
            const written = Effect.forEach(this.manifestsToUpdate, ({ manifestPath }) =>
                Effect.map(
                    Effect.flatMap(texted(tree, manifestPath), (text) => write(text, version, manifestPath)),
                    (text) => ({ manifestPath, text }),
                ),
            );
            return run(
                Effect.map(
                    written,
                    Array.map(({ manifestPath, text }) => {
                        tree.write(manifestPath, text);
                        return `New version ${version} written to manifest: ${manifestPath}`;
                    }),
                ),
            );
        }

        override updateProjectDependencies(): Promise<string[]> {
            return Promise.resolve([]);
        }
    };

const relocked =
    (actions: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
    (cwd, { dryRun, rootVersionActionsOptions }) =>
        run(
            Effect.gen(function* () {
                const [fs, { skipLockFileUpdate }] = yield* Effect.all([FileSystem.FileSystem, Schema.decodeEffect(Unlocked)(rootVersionActionsOptions ?? {})]);
                const nodes = dryRun === true || skipLockFileUpdate === true ? [] : Object.values((yield* Effect.sync(readCachedProjectGraph)).nodes).filter(({ data }) => data.release?.version?.versionActions === actions);
                const locks = Array.dedupeWith(
                    Array.filterMap(nodes, ({ data }) => Schema.decodeUnknownResult(Locked)(data.release?.version?.versionActionsOptions)),
                    (left: typeof Locked.Type, right: typeof Locked.Type) => left.lock === right.lock,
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

export { Locked, newest, relocked, texted, versionActions };
