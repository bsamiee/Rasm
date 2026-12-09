import { Buffer } from 'node:buffer';
import { availableParallelism } from 'node:os';
import { dirname, resolve } from 'node:path';
import process, { env } from 'node:process';
import { deserialize, serialize } from 'node:v8';
import { hashObject, parseExecutor } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Effect, Exit, Formatter, Record, Schema, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNNER = resolve(import.meta.dirname, import.meta.filename.endsWith('.ts') ? 'runner.ts' : 'runner.js');

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration relative to the workspace root, its folder the working directory' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Names of Vitest projects to run' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: 'Folder of test attachments, relative to the workspace root' }),
    benchmark: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Runs matching benchmark files instead of test files' }),
}).annotate({
    description: 'Runs Vitest over configured projects (batched for test targets, serial for browser and benchmark targets), an error no project owns failing each task',
});

const Run = Schema.Struct({
    root: Schema.String,
    words: Schema.Array(Schema.String),
    browser: Schema.Boolean,
    maxWorkers: Schema.optionalKey(Schema.Int),
    group: Schema.NonEmptyArray(
        Schema.Struct({
            id: Schema.String,
            options: Schema.toType(Options),
            project: Schema.Struct({ data: Schema.Struct({ root: Schema.String }) }),
        }),
    ),
});

const TaskResult = Schema.Struct({
    task: Schema.String,
    result: Schema.Struct({
        success: Schema.Boolean,
        terminalOutput: Schema.String,
        startTime: Schema.optionalKey(Schema.Finite),
        endTime: Schema.optionalKey(Schema.Finite),
    }),
});

const Outcome = Schema.Union([Schema.Struct({ ok: Schema.Literal(true), results: Schema.Array(TaskResult) }), Schema.Struct({ ok: Schema.Literal(false), error: Schema.String })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor.batch(Options, (tasks, { root }) => {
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
                const encoded = yield* Schema.encodeEffect(Run)({ root, words, browser, group, ...(maxWorkers !== undefined && { maxWorkers }) }).pipe(Effect.orDie);
                const runner = groups.length === 1 && !browser && env['VITEST'] !== 'true' ? yield* Effect.promise(() => import('#/executors/run/runner')) : undefined;
                const outcome =
                    runner === undefined
                        ? Effect.map(
                              ChildProcess.make(process.execPath, [RUNNER], {
                                  cwd,
                                  env: { ...env, NODE_ENV: env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' },
                                  detached: false,
                                  stdin: Stream.succeed(serialize(encoded)),
                                  stdout: 'inherit',
                                  stderr: 'inherit',
                                  additionalFds: { fd3: { type: 'output' } },
                              }),
                              (handle) => handle.getOutputFd(3),
                          ).pipe(
                              Stream.unwrap,
                              Stream.runCollect,
                              Effect.map((chunks) => {
                                  const raw: unknown = deserialize(Buffer.concat(chunks));
                                  return raw;
                              }),
                              Effect.flatMap(Schema.decodeUnknownEffect(Outcome)),
                          )
                        : Effect.acquireUseRelease(
                              Effect.sync(() => {
                                  const previous = { cwd: process.cwd(), env: { NODE_ENV: env['NODE_ENV'], TEST: env['TEST'], VITEST: env['VITEST'] }, exitCode: process.exitCode };
                                  process.chdir(cwd);
                                  Object.assign(env, { NODE_ENV: env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' });
                                  process.exitCode = undefined;
                                  return previous;
                              }),
                              () => Effect.promise(() => runner.runGroup(encoded)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Outcome))),
                              (previous) =>
                                  Effect.sync(() => {
                                      process.chdir(previous.cwd);
                                      Object.assign(env, ...(previous.env.NODE_ENV === undefined ? [] : [{ NODE_ENV: previous.env.NODE_ENV }]), ...(previous.env.TEST === undefined ? [] : [{ TEST: previous.env.TEST }]), ...(previous.env.VITEST === undefined ? [] : [{ VITEST: previous.env.VITEST }]));
                                      Reflect.deleteProperty(previous.env.NODE_ENV === undefined ? env : {}, 'NODE_ENV');
                                      Reflect.deleteProperty(previous.env.TEST === undefined ? env : {}, 'TEST');
                                      Reflect.deleteProperty(previous.env.VITEST === undefined ? env : {}, 'VITEST');
                                      process.exitCode = previous.exitCode;
                                  }),
                          );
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
