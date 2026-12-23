import type { ExecutorContext, ProjectGraph, Task, Tree } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Array, DateTime, Effect, Function, Option, Order, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import type { VersionActions } from 'nx/release';
import { createNxReleaseConfig, DEFAULT_VERSION_ACTIONS_PATH, handleNxReleaseConfigError, type NxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';
import { createReleaseGraph } from 'nx/src/command-line/release/utils/release-graph';
import { GithubRemoteReleaseClient } from 'nx/src/command-line/release/utils/remote-release-clients/github';
import { ReleaseVersion } from 'nx/src/command-line/release/utils/shared';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { findCycle } from 'nx/src/tasks-runner/task-graph-utils';
import { NxError } from '#/errors';
import { Reach } from '#/reach';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/v;
const DELIVERY = ['attach', 'nx-release-publish'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const names = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Needs = Schema.Struct({ platforms: Schema.Array(NxWorkspace.Platform).pipe(Schema.withDecodingDefaultKey(Effect.succeed(NxWorkspace.Platform.literals))), credentials: names, technologies: names });

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
    return error === null ? nxReleaseConfig : yield* Effect.promise(() => handleNxReleaseConfigError(error));
});

const findTag = Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'root'>, project: string, ...scope: readonly string[]) {
    const [nxReleaseConfig, { stdout }] = yield* Effect.all([config(context), run(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', ...scope], { cwd: context.root })], { concurrency: 'unbounded' });
    const tags = Function.constant(Promise.resolve(stdout.split('\n').filter((line) => line.length > 0)));
    const found = yield* Effect.forEach(
        Record.toEntries(nxReleaseConfig.groups).filter(([, { projects }]) => projects.includes(project)),
        ([releaseGroupName, group]) => Effect.promise(() => getLatestGitTagForPattern(group.releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project), releaseGroupName }, tags, group.releaseTag)),
        { concurrency: 'unbounded' },
    );
    return Array.findFirst(found, Predicate.isNotNull);
});

const Release = {
    isDefaultVersionActions: (path: string | undefined): boolean => path === DEFAULT_VERSION_ACTIONS_PATH,
    config,
    graph: (spec: { readonly tree: Tree; readonly projectGraph: ProjectGraph; readonly nxReleaseConfig: NxReleaseConfig; readonly projects: readonly string[]; readonly firstRelease?: boolean; readonly verbose?: boolean; readonly skipVersionResolution?: boolean }) =>
        Effect.promise(() => createReleaseGraph({ tree: spec.tree, projectGraph: spec.projectGraph, nxReleaseConfig: spec.nxReleaseConfig, filters: { projects: [...spec.projects] }, firstRelease: spec.firstRelease ?? false, verbose: spec.verbose ?? false, skipVersionResolution: spec.skipVersionResolution ?? true })),
    tag: (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>) => Effect.fromNullishOr(context.projectName).pipe(Effect.flatMap((project) => findTag(context, project, '--points-at', 'HEAD'))),
    latestTag: (context: Parameters<typeof findTag>[0], project: string) => findTag(context, project),
    deliveries: Effect.fnUntraced(function* (projectGraph: ProjectGraph, projects: readonly string[]) {
        const { tasks, dependencies } = createTaskGraph(projectGraph, {}, [...projects], [...DELIVERY], 'release', {});
        const cycle = findCycle({ dependencies });
        yield* cycle === null ? Effect.void : NxError.of({ _tag: 'Refused', detail: `delivery tasks wait on each other: ${cycle.join(' -> ')}` }, projects.join(', '));
        const awaited = ({ id }: Task) => (dependencies[id] ?? []).flatMap((dependency) => Array.fromNullishOr(tasks[dependency.id]));
        const publishes = ({ target }: Task) => target.target === DELIVERY[1];
        return yield* Effect.forEach(
            projects,
            Effect.fnUntraced(function* (project) {
                const own = Record.values(tasks).filter(({ target }) => target.project === project && DELIVERY.some((name) => name === target.target));
                const reached = Reach.from(own, (task) => awaited(task).filter((next) => next.target.project === project || !publishes(next)));
                const needs = yield* Effect.forEach(reached, ({ id, target }) => NxWorkspace.decode(Needs, id)(projectGraph.nodes[target.project]?.data.targets?.[target.target]?.metadata ?? {}));
                return {
                    project,
                    targets: own.map(({ target }) => target.target),
                    platforms: NxWorkspace.Platform.literals.filter((platform) => needs.every(({ platforms }) => platforms.includes(platform))),
                    credentials: Array.dedupe(needs.flatMap(Struct.get('credentials'))),
                    technologies: Array.dedupe(needs.flatMap(Struct.get('technologies'))),
                    after: Array.dedupe(own.filter(publishes).flatMap(awaited).filter(publishes).map(({ target }) => target.project)),
                };
            }),
        );
    }),
    gitTag: (options: ConstructorParameters<typeof ReleaseVersion>[0]): string => new ReleaseVersion(options).gitTag,
    githubRepo: (releaseGroup: Pick<VersionActions['releaseGroup'], 'changelog'>, subject: string) =>
        Effect.fromNullishOr(GithubRemoteReleaseClient.resolveRepoData(releaseGroup.changelog !== false && Predicate.isObject(releaseGroup.changelog.createRelease) ? releaseGroup.changelog.createRelease : false)).pipe(
            Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'GitHub repository of the origin remote' }, subject)),
        ),
    latestSemver: (versions: readonly string[], logText: string): { readonly currentVersion: string; readonly logText: string } | null => Array.match(Array.filterMap(versions, SemVer.parse), { onEmpty: () => null, onNonEmpty: (found) => ({ currentVersion: SemVer.format(Array.max(found, SemVer.Order)), logText }) }),
    selectNewest: <A extends { readonly version: SemVer.SemVer; readonly published?: DateTime.Utc | undefined }>(current: SemVer.SemVer, releases: readonly A[]): Option.Option<A> => {
        const since = Option.flatMapNullishOr(
            Array.findFirst(releases, ({ version }) => SemVer.equals(version, current)),
            ({ published }) => published,
        );
        const counted = releases.filter(
            ({ version, published }) => SemVer.isGreaterThan(version, current) && (!SemVer.isPrerelease(version) || (!version.prerelease.some((id) => Predicate.isString(id) && COMMIT.test(id)) && !Option.exists(Option.all([since, Option.fromUndefinedOr(published)]), ([at, held]) => DateTime.isLessThan(held, at)))),
        );
        return Option.map(Option.liftPredicate(counted, Array.isReadonlyArrayNonEmpty<A>), Array.max(Order.mapInput(SemVer.Order, ({ version }: A) => version)));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Release };
