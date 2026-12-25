import type { ExecutorContext } from '@nx/devkit';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Effect, Option, Predicate, Record } from 'effect';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';
import { readConfig } from '#/release/read-config';

// --- [OPERATIONS] ----------------------------------------------------------------------

const tagAtHead = Effect.fnUntraced(function* (context: Pick<ExecutorContext, 'nxJsonConfiguration' | 'projectGraph' | 'projectName' | 'root'>, { dryRun = false }: { readonly dryRun?: boolean } = {}) {
    const project = yield* Effect.fromNullishOr(context.projectName);
    const [{ groups }, { stdout }] = yield* Effect.all([readConfig(context), runProcess(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: context.root })], { concurrency: 'unbounded' });
    const tags = stdout.split('\n').filter((line) => line.length > 0);
    const matches = yield* Effect.forEach(
        Record.toEntries(groups).filter(([, { projects }]) => projects.includes(project)),
        ([releaseGroupName, { releaseTag }]) => Effect.promise(() => getLatestGitTagForPattern(releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project), releaseGroupName }, () => Promise.resolve(tags), releaseTag)),
        { concurrency: 'unbounded' },
    );
    const release = Array.findFirst(matches, Predicate.isNotNull);
    return yield* dryRun || Option.isSome(release) ? Effect.succeed(release) : Cause.done(`skipped ${project}: no tag at HEAD`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { tagAtHead };
