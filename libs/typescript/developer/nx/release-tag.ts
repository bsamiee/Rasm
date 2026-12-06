import type { ExecutorContext } from '@nx/devkit';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, Function, Predicate, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadReleaseConfig = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph }: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph'>) {
    const { createNxReleaseConfig } = yield* Effect.tryPromise({
        try: () => import('nx/src/command-line/release/config/config'),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx release config module'),
    });
    const { error, nxReleaseConfig } = yield* Effect.tryPromise({
        try: () => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to resolve nx.json release configuration'),
    });
    return error === null ? nxReleaseConfig : yield* new Cause.UnknownError(error, `nx.json release: ${error.code}`);
});

const readReleaseTag = Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>) {
    const project = yield* Effect.fromNullishOr(context.projectName);
    const [nxReleaseConfig, gitModule, { stdout }] = yield* Effect.all(
        [
            loadReleaseConfig(context),
            Effect.tryPromise({
                try: () => import('nx/src/command-line/release/utils/git'),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx release git module'),
            }),
            run(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: context.root }),
        ],
        { concurrency: 'unbounded' },
    );
    const tags = stdout.split('\n').filter((line) => line.length > 0);
    const owners = Record.toEntries(nxReleaseConfig.groups).filter(([, { projects }]) => projects.includes(project));
    const [sanitized, listed] = [gitModule.sanitizeProjectNameForGitTag(project), Function.constant(Promise.resolve(tags))];
    const reads = owners.map(([releaseGroupName, { releaseTag: patternConfig }]) =>
        Effect.tryPromise({
            try: () => gitModule.getLatestGitTagForPattern(patternConfig.pattern, { projectName: sanitized, releaseGroupName }, listed, patternConfig),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to read release tags of group ${releaseGroupName}`),
        }),
    );
    return Array.findFirst(yield* Effect.all(reads, { concurrency: 'unbounded' }), Predicate.isNotNull);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const releaseTag = Object.assign(readReleaseTag, { config: loadReleaseConfig });

// --- [EXPORTS] -------------------------------------------------------------------------

export { releaseTag };
