import { availableParallelism } from 'node:os';
import { dirname, resolve } from 'node:path';
import process, { env } from 'node:process';
import { hashObject, parseExecutor } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Effect, Exit, Formatter, Record, Stream, Struct } from 'effect';
import { Request } from '#/executors/run/request';

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor.batch(
    Request.Options.annotate({
        description: 'Runs Vitest over configured projects (batched for test targets, serial for browser and benchmark targets), an error no project owns failing each task',
    }),
    (tasks, { root }) => {
        const normalized = tasks.map((task) => {
            const executorName = task.options.benchmark === undefined ? task.project.data.targets?.[task.target]?.executor : undefined;
            return executorName !== undefined && parseExecutor(executorName)[1] === 'bench' ? { ...task, options: { ...task.options, benchmark: true } } : task;
        });
        const groups = Record.values(Array.groupBy(normalized, ({ options }) => hashObject(Struct.omit(options, ['projects', 'attachmentsDir']))));
        const maxWorkers = groups.length > 1 ? Math.max(1, Math.floor(availableParallelism() / groups.length)) : undefined;
        return Stream.fromIterable(groups).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const { config, __unparsed__: words } = Array.headNonEmpty(group).options;
                    const browser = group.some((task) => {
                        const executorName = task.project.data.targets?.[task.target]?.executor;
                        return executorName !== undefined && parseExecutor(executorName)[1] === 'browser';
                    });
                    const cwd = dirname(resolve(root, config));
                    const request = Request.make({ root, words, group, ...(maxWorkers !== undefined && { maxWorkers }) });
                    const runner = groups.length === 1 && !browser && env['VITEST'] !== 'true' ? yield* Effect.promise(() => import('#/executors/run/runner')) : undefined;
                    const outcome =
                        runner === undefined
                            ? Request.fork(request)
                            : Effect.acquireRelease(
                                  Effect.sync(() => {
                                      const previous = { cwd: process.cwd(), env: { NODE_ENV: env['NODE_ENV'], TEST: env['TEST'], VITEST: env['VITEST'] }, exitCode: process.exitCode };
                                      process.chdir(cwd);
                                      Object.assign(env, { NODE_ENV: env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' });
                                      process.exitCode = undefined;
                                      return previous;
                                  }),
                                  (previous) =>
                                      Effect.sync(() => {
                                          process.chdir(previous.cwd);
                                          Object.assign(env, ...(previous.env.NODE_ENV === undefined ? [] : [{ NODE_ENV: previous.env.NODE_ENV }]), ...(previous.env.TEST === undefined ? [] : [{ TEST: previous.env.TEST }]), ...(previous.env.VITEST === undefined ? [] : [{ VITEST: previous.env.VITEST }]));
                                          Reflect.deleteProperty(previous.env.NODE_ENV === undefined ? env : {}, 'NODE_ENV');
                                          Reflect.deleteProperty(previous.env.TEST === undefined ? env : {}, 'TEST');
                                          Reflect.deleteProperty(previous.env.VITEST === undefined ? env : {}, 'VITEST');
                                          process.exitCode = previous.exitCode;
                                      }),
                              ).pipe(Effect.andThen(runner.runGroup(request)), Effect.scoped);
                    const [startTime, exit, endTime] = yield* Effect.all([Clock.currentTimeMillis, Effect.exit(outcome), Clock.currentTimeMillis]);
                    const results = Exit.match(exit, {
                        onFailure: (cause) => group.map(({ id }) => ({ task: id, result: { success: false, terminalOutput: cause.pipe(Cause.squash, Formatter.format) } })),
                        onSuccess: (decoded) => (decoded.ok ? decoded.results : group.map(({ id }) => ({ task: id, result: { success: false, terminalOutput: decoded.error } }))),
                    });
                    return results.map(({ task, result }) => ({ task, result: { startTime, endTime, ...result } }));
                }, Effect.scoped),
                { concurrency: availableParallelism(), unordered: true },
            ),
            Stream.flattenIterable,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
