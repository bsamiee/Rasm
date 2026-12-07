import type { ExecutorContext } from '@nx/devkit';
import { run } from '@rasm/process/run';
import { Array, Effect, Function, Predicate, Record } from 'effect';
import { NxError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { createNxReleaseConfig } = yield* Effect.tryPromise({ try: () => import('nx/src/command-line/release/config/config'), catch: NxError.of({ _tag: 'Failed' }, 'nx release config module') });
    const { error, nxReleaseConfig } = yield* Effect.tryPromise({ try: () => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release), catch: NxError.of({ _tag: 'Failed' }, 'nx.json release') });
    return error === null ? nxReleaseConfig : yield* NxError.of({ _tag: 'Failed' }, `nx.json release ${error.code}`)(error);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const releaseTag = Object.assign(
    Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>) {
        const project = yield* Effect.fromNullishOr(context.projectName);
        const [nxReleaseConfig, git, { stdout }] = yield* Effect.all(
            [config(context), Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/git'), catch: NxError.of({ _tag: 'Failed' }, 'nx release git module') }), run(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: context.root })],
            { concurrency: 'unbounded' },
        );
        const tags = Function.constant(Promise.resolve(stdout.split('\n').filter((line) => line.length > 0)));
        const found = yield* Effect.forEach(
            Record.toEntries(nxReleaseConfig.groups).filter(([, { projects }]) => projects.includes(project)),
            ([releaseGroupName, group]) => Effect.tryPromise({ try: () => git.getLatestGitTagForPattern(group.releaseTag.pattern, { projectName: git.sanitizeProjectNameForGitTag(project), releaseGroupName }, tags, group.releaseTag), catch: NxError.of({ _tag: 'Failed' }, `release tags of group ${releaseGroupName}`) }),
            { concurrency: 'unbounded' },
        );
        return Array.findFirst(found, Predicate.isNotNull);
    }),
    { config },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { releaseTag };
