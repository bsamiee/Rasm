import type { ExecutorContext, ProjectGraph, Tree } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Array, Cause, DateTime, Effect, Function, Option, Order, Predicate, Record, SemVer } from 'effect';
import type { VersionActions } from 'nx/release';
import { createNxReleaseConfig, DEFAULT_VERSION_ACTIONS_PATH, handleNxReleaseConfigError, type NxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';
import { createReleaseGraph } from 'nx/src/command-line/release/utils/release-graph';
import { GithubRemoteReleaseClient } from 'nx/src/command-line/release/utils/remote-release-clients/github';
import { ReleaseVersion } from 'nx/src/command-line/release/utils/shared';
import { NxError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
    return error === null ? nxReleaseConfig : yield* Effect.promise(() => handleNxReleaseConfigError(error));
});

const Release = {
    isDefaultVersionActions: (path: string | undefined): boolean => path === DEFAULT_VERSION_ACTIONS_PATH,
    config,
    graph: (spec: { readonly tree: Tree; readonly projectGraph: ProjectGraph; readonly nxReleaseConfig: NxReleaseConfig; readonly projects: readonly string[]; readonly firstRelease?: boolean; readonly verbose?: boolean; readonly skipVersionResolution?: boolean }) =>
        Effect.promise(() => createReleaseGraph({ tree: spec.tree, projectGraph: spec.projectGraph, nxReleaseConfig: spec.nxReleaseConfig, filters: { projects: [...spec.projects] }, firstRelease: spec.firstRelease ?? false, verbose: spec.verbose ?? false, skipVersionResolution: spec.skipVersionResolution ?? true })),
    tag: Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>, { dryRun }: { readonly dryRun: boolean }) {
        const project = yield* Effect.fromNullishOr(context.projectName);
        const [nxReleaseConfig, { stdout }] = yield* Effect.all([config(context), run(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: context.root })], { concurrency: 'unbounded' });
        const tags = Function.constant(Promise.resolve(stdout.split('\n').filter((line) => line.length > 0)));
        const found = yield* Effect.forEach(
            Record.toEntries(nxReleaseConfig.groups).filter(([, { projects }]) => projects.includes(project)),
            ([releaseGroupName, group]) => Effect.promise(() => getLatestGitTagForPattern(group.releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project), releaseGroupName }, tags, group.releaseTag)),
            { concurrency: 'unbounded' },
        );
        const held = Array.findFirst(found, Predicate.isNotNull);
        return yield* !dryRun && Option.isNone(held) ? Cause.done(`skipped ${project}: no tag at HEAD`) : Effect.succeed(held);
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
