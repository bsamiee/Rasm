import type { ExecutorContext } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Array, DateTime, Effect, Function, Option, Order, Predicate, Record, SemVer } from 'effect';
import { createNxReleaseConfig, handleNxReleaseConfigError } from 'nx/src/command-line/release/config/config';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
    return error === null ? nxReleaseConfig : yield* Effect.promise(() => handleNxReleaseConfigError(error));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Release = {
    config,
    tag: Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>) {
        const project = yield* Effect.fromNullishOr(context.projectName);
        const [nxReleaseConfig, { stdout }] = yield* Effect.all([config(context), run(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: context.root })], { concurrency: 'unbounded' });
        const tags = Function.constant(Promise.resolve(stdout.split('\n').filter((line) => line.length > 0)));
        const found = yield* Effect.forEach(
            Record.toEntries(nxReleaseConfig.groups).filter(([, { projects }]) => projects.includes(project)),
            ([releaseGroupName, group]) => Effect.promise(() => getLatestGitTagForPattern(group.releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project), releaseGroupName }, tags, group.releaseTag)),
            { concurrency: 'unbounded' },
        );
        return Array.findFirst(found, Predicate.isNotNull);
    }),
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
