import { createWriteStream } from 'node:fs';
import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { dirname, relative, resolve } from 'node:path';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { findProjectForPath, hashObject } from '@nx/devkit/internal';
import { batchExecutor, UnparsedArguments } from '@rasm/nx/runtime';
import { Array, Cause, Clock, Effect, Exit, Formatter, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';
import type { CliOptions, parseCLI, TestsNotFoundError, Vitest } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration file the run loads, relative to the workspace root, whose folder the run starts from' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Vitest projects the task runs, passed as --project' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: "Folder the task's projects write attachments to, relative to the workspace root, the run's attachmentsDir where the task runs alone" }),
    __unparsed__: UnparsedArguments,
}).annotate({
    title: 'Test',
    description: "Runs vitest run once in a child process over projects of tasks sharing a configuration and its options, with one Vite server and one worker pool the configuration's maxWorkers sizes, and decides each task from test modules of its own projects",
});
const Run = Schema.fromJsonString(Schema.Struct({ root: Schema.String, group: Schema.NonEmptyArray(Schema.Struct({ id: Schema.String, options: Schema.toType(Options), project: Schema.Struct({ data: Schema.Struct({ root: Schema.String }) }) })) }));
const Outcome = Schema.Exit(Schema.Array(Schema.Struct({ task: Schema.String, result: Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.optionalKey(Schema.Finite), endTime: Schema.optionalKey(Schema.Finite) }) })), Schema.ErrorInstance(), Schema.Defect()).pipe(
    Schema.toCodecJson,
    Schema.fromJsonString,
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = Effect.gen(function* () {
    const { root, group } = yield* Effect.flatMap(
        Effect.promise(() => text(process.stdin)),
        Schema.decodeEffect(Run),
    );
    const { config, attachmentsDir, __unparsed__: words } = Array.headNonEmpty(group).options;
    const entry = resolve(root, config);
    const require: (specifier: 'vitest/node') => { readonly createVitest: (options: CliOptions) => Promise<Vitest>; readonly parseCLI: typeof parseCLI; readonly TestsNotFoundError: typeof TestsNotFoundError } = createRequire(entry);
    const node = require('vitest/node');
    const { filter, options } = node.parseCLI(['vitest', 'run', ...words]);
    const alone = group.length === 1;
    const vitest = yield* Effect.tryPromise({
        try: () => node.createVitest({ allowOnly: false, update: 'none', ...options, config: entry, watch: false, project: group.flatMap((task) => task.options.projects), ...(alone && attachmentsDir !== undefined && { attachmentsDir: resolve(root, attachmentsDir) }) }),
        catch: (cause) => new Cause.UnknownError(cause, `${config} does not start Vitest`),
    });
    const homes = new Map(group.map(({ id, project }) => [alone ? '.' : project.data.root, id]));
    const owner = (at: string) => findProjectForPath(relative(root, at), homes);
    const owners = new Map(vitest.projects.map((project) => [project.name, owner(project.config.root)]));
    vitest.projects.forEach((project) => {
        const folder = group.find(({ id }) => id === owners.get(project.name))?.options.attachmentsDir;
        Object.assign(project.config, folder !== undefined && { attachmentsDir: resolve(root, folder) });
    });
    yield* Effect.tryPromise({ try: () => vitest.start(filter), catch: (cause) => new Cause.UnknownError(cause, `vitest run over ${config} stops before it reports`) }).pipe(
        Effect.catchIf(({ cause }) => cause instanceof node.TestsNotFoundError, Effect.succeed),
        Effect.ensuring(Effect.promise(() => vitest.close())),
    );
    const reports = [
        ...[...vitest.state.idMap.values()].flatMap(({ file, fullName, result }) => (result?.state === 'fail' ? (result.errors ?? []) : []).map(({ stack, message }) => ({ by: owners.get(file.projectName ?? ''), said: `FAIL ${file.projectName} ${fullName}\n${stack ?? message}` }))),
        ...(vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : vitest.state.getUnhandledErrors()).map((error) => ({ by: Predicate.hasProperty(error, 'VITEST_TEST_PATH') && Predicate.isString(error.VITEST_TEST_PATH) ? owner(error.VITEST_TEST_PATH) : null, said: `unhandled error: ${Formatter.format(error)}` })),
    ];
    const exited = reports.length === 0 && Predicate.isTruthy(process.exitCode) ? [{ by: null, said: `vitest run over ${config} sets exit code ${process.exitCode} with no test failing, as a run-level check such as the import duration limit failed` }] : [];
    return group.map(({ id }) => {
        const own = vitest.state.getFiles().filter(({ projectName = '' }) => owners.get(projectName) === id);
        const lines = [...(own.length > 0 || vitest.config.passWithNoTests ? [] : [`no test module of ${id} ran`]), ...[...reports, ...exited].filter(({ by }) => (by ?? id) === id).map(Struct.get('said'))];
        const times = own.flatMap(({ result, prepareDuration = 0, environmentLoad = 0, setupDuration = 0, collectDuration = 0 }) => (result?.startTime === undefined ? [] : [result.startTime - prepareDuration - environmentLoad - setupDuration - collectDuration, result.startTime + (result.duration ?? 0)]));
        return { task: id, result: { success: lines.length === 0 && own.every(({ result }) => result?.state !== 'fail'), terminalOutput: lines.join('\n'), ...(times.length > 0 && { startTime: Math.round(Math.min(...times)), endTime: Math.round(Math.max(...times)) }) } };
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = batchExecutor(Options, (tasks, { root }) =>
    Stream.fromIterable(Record.values(Array.groupBy(tasks, ({ options }) => hashObject(Struct.omit(options, ['projects', 'attachmentsDir']))))).pipe(
        Stream.mapEffect(
            Effect.fnUntraced(function* (group) {
                const { config } = Array.headNonEmpty(group).options;
                const child = ChildProcess.make(process.execPath, [import.meta.filename], {
                    cwd: dirname(resolve(root, config)),
                    env: { NODE_ENV: 'test', ...process.env, TEST: 'true', VITEST: 'true' },
                    detached: false,
                    stdin: Schema.encodeEffect(Run)({ root, group }).pipe(Effect.orDie, Stream.fromEffect, Stream.encodeText),
                    stdout: 'inherit',
                    stderr: 'inherit',
                    additionalFds: { fd3: { type: 'output' } },
                });
                const outcome = Effect.flatMap(Stream.unwrap(Effect.map(child, (handle) => handle.getOutputFd(3))).pipe(Stream.decodeText, Stream.mkString), Schema.decodeEffect(Outcome));
                const [startTime, exit, endTime] = yield* Effect.all([Clock.currentTimeMillis, outcome.pipe(Effect.flatten, Effect.exit), Clock.currentTimeMillis]);
                const results = Exit.isSuccess(exit) ? exit.value : group.map(({ id }) => ({ task: id, result: { success: false, terminalOutput: exit.cause.pipe(Cause.squash, Formatter.format) } }));
                return results.map(({ task, result }) => ({ task, result: { startTime, endTime, ...result } }));
            }, Effect.scoped),
            { concurrency: availableParallelism(), unordered: true },
        ),
        Stream.flattenIterable,
    ),
);

if (import.meta.main) {
    run.pipe(
        Effect.exit,
        Effect.flatMap(Schema.encodeEffect(Outcome)),
        Effect.map((outcome) => createWriteStream('', { fd: 3 }).end(outcome)),
        Effect.runFork,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
