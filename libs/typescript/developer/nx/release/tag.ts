import type { ExecutorContext } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Function, Predicate, Record } from 'effect';
import { createNxReleaseConfig, handleNxReleaseConfigError } from 'nx/src/command-line/release/config/config';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
    return error === null ? nxReleaseConfig : yield* Effect.promise(() => handleNxReleaseConfigError(error));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const releaseTag = Object.assign(
    Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>) {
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
    { config },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { releaseTag };
