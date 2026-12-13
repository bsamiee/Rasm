import { availableParallelism } from 'node:os';
import { env } from 'node:process';
import { hashObject, parseExecutor } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Effect, Exit, Formatter, Record, Stream, Struct } from 'effect';
import { Request } from '#/executors/run/request';

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor.batch(
    Request.fields.group.value.fields.options.annotate({
        description: 'Runs Vitest over configured projects (batched for test targets, serial for browser and benchmark targets), an error no project owns failing each task',
    }),
    (tasks, { root, target }) => {
        const browser = target?.executor !== undefined && parseExecutor(target.executor)[1] === 'browser';
        const groups = Record.values(Array.groupBy(tasks, ({ options }) => hashObject(Struct.omit(options, ['projects', 'attachmentsDir']))));
        const maxWorkers = groups.length > 1 ? Math.max(1, Math.floor(availableParallelism() / groups.length)) : undefined;
        const inProcess = groups.length === 1 && !browser && env['VITEST'] !== 'true';
        return Stream.fromIterable(groups).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const request = Request.make({ root, words: Array.headNonEmpty(group).options.__unparsed__, group, ...(maxWorkers !== undefined && { maxWorkers }) });
                    const outcome = inProcess
                        ? Effect.flatMap(
                              Effect.promise(() => import('#/executors/run/runner')),
                              ({ runGroup }) => runGroup(request),
                          )
                        : Request.fork(request);
                    const [startTime, exit, endTime] = yield* Effect.all([Clock.currentTimeMillis, Effect.exit(outcome), Clock.currentTimeMillis]);
                    const results = Exit.match(exit, {
                        onFailure: (cause) => group.map(({ id }) => ({ task: id, result: { success: false, terminalOutput: cause.pipe(Cause.squash, Formatter.format) } })),
                        onSuccess: (decoded) => (decoded.ok ? decoded.results : group.map(({ id }) => ({ task: id, result: { success: false, terminalOutput: decoded.error } }))),
                    });
                    return results.map(({ task, result }) => ({ task, result: { startTime, endTime, ...result } }));
                }),
                { concurrency: availableParallelism(), unordered: true },
            ),
            Stream.flattenIterable,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
