import { writeFile } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, resolve } from 'node:path';
import process, { arch, platform, versions } from 'node:process';
import { Writable } from 'node:stream';
import { bytes } from 'node:stream/consumers';
import { format, promisify } from 'node:util';
import { deserialize, serialize } from 'node:v8';
import { Suite } from '@rasm/benchmark/suite';
import type { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Effect, Function, Logger, Match, MutableRef, Number, Option, Order, Result, Schema, Semaphore, Stream, String, Struct, UndefinedOr } from 'effect';
import type { ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { SerializedError } from 'vitest';
import type { CliOptions, parseCLI, TestModule, TestsNotFoundError, version, Vite, Vitest, VitestOptions } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration relative to the workspace root, its folder the working directory' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Names of Vitest projects to run' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: 'Folder of test attachments, relative to the workspace root' }),
    benchmark: Schema.Boolean.annotate({ description: 'Runs matching benchmark files instead of test files', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
}).annotate({ description: 'Runs each Nx task in its own Vitest process, on as many workers as its weight' });

const Request = Schema.Struct({ ...Options.fields, root: Schema.String, words: Schema.Array(Schema.String), maxWorkers: Schema.Int.check(Schema.isGreaterThan(0)) });
const Outcome = Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, ...Struct.Record(['startTime', 'endTime'], Schema.optionalKey(Schema.Finite)), benchmarks: Suite.Case.pipe(Schema.Array, Schema.optionalKey), host: Suite.Measurement.fields.host });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeRequest = Schema.encodeEffect(Request);
const decodeRequest = Schema.decodeUnknownEffect(Request);
const decodeOutcome = Schema.decodeUnknownEffect(Outcome);
const decodeHostMeta = Schema.decodeUnknownOption(Outcome.mapFields(Struct.pick(['host'])));
const decodeBenchMeta = Schema.decodeUnknownResult(Schema.Struct({ benchmarks: Schema.optionalKey(Schema.Record(Schema.String, Suite.Case.mapFields(Struct.pick(['metrics', 'digest'])))) }));
const decodeEntry = Schema.decodeUnknownResult(Suite.Case);

const causes = (error: SerializedError): readonly SerializedError[] => [error, ...Array.fromNullishOr(error.cause).flatMap(causes)];
const failure = (cause: Cause.Cause<unknown>) => Effect.succeed({ success: false, terminalOutput: Cause.pretty(cause) });

const execute = Effect.fnUntraced(function* ({ root, words, maxWorkers, config, attachmentsDir, projects, benchmark }: typeof Request.Type) {
    const mode = benchmark ? 'bench' : 'run';
    const entry = resolve(root, config);
    const require: (specifier: 'vitest/node') => { readonly createVitest: (options: CliOptions, viteOverrides: Vite.UserConfig, vitestOptions: VitestOptions) => Promise<Vitest>; readonly parseCLI: typeof parseCLI; readonly TestsNotFoundError: typeof TestsNotFoundError; readonly version: typeof version } =
        createRequire(entry);
    const { node, filter, options } = yield* Effect.try({
        try: () => {
            const vitestModule = require('vitest/node');
            return { node: vitestModule, ...vitestModule.parseCLI(['vitest', mode, ...words]) };
        },
        catch: (cause) => new Cause.UnknownError(cause, `${config} does not prepare Vitest`),
    });
    const projectNames = new Set(projects);
    const isSharded = options.shard !== undefined;
    const errorText = MutableRef.make('');
    const stderr = new Writable({
        decodeStrings: false,
        write: (chunk: string, _, done) => {
            MutableRef.update(errorText, String.concat(chunk));
            done();
        },
    });
    const vitest = yield* Effect.tryPromise({
        try: () =>
            node.createVitest(
                {
                    ...options,
                    configLoader: 'native',
                    bail: 0,
                    retry: 0,
                    passWithNoTests: isSharded,
                    allowOnly: false,
                    update: 'none',
                    config: entry,
                    watch: false,
                    ...(benchmark && { benchmarkOnly: true, coverage: { enabled: false } }),
                    project: [...projectNames].filter(String.isNonEmpty).flatMap((name) => (benchmark ? [name, `${name} (bench)`] : [name])),
                    ...(attachmentsDir !== undefined && { attachmentsDir: resolve(root, attachmentsDir) }),
                },
                {},
                { stderr },
            ),
        catch: (cause) => new Cause.UnknownError(cause, `${config} does not start Vitest`),
    });
    const allProjects = vitest.projects;
    const { testModules, unhandledErrors } = yield* Effect.gen(function* () {
        const parents = new Map(vitest.config.resolvedProjects.flatMap(({ hidden, viteConfig, projectConfig }) => (hidden === true ? [[viteConfig, projectConfig.name] as const] : [])));
        const selectedProjects = allProjects.filter((project) => project.config.benchmark.enabled === benchmark);
        const unownedNames = selectedProjects
            .filter((project) => !projectNames.has(parents.get(project.viteConfig) ?? (benchmark ? project.serializedConfig.benchmark.projectName : project.name)))
            .map(Struct.get('name'))
            .toSorted();
        yield* Effect.forEach(
            [vitest, ...selectedProjects],
            ({ config: resolvedConfig }) =>
                Effect.sync(() => {
                    Object.assign(resolvedConfig, { maxWorkers: Number.min(resolvedConfig.maxWorkers, maxWorkers) });
                    Object.assign(resolvedConfig.benchmark, benchmark && { retainSamples: true });
                }),
            { discard: true },
        );
        return yield* unownedNames.length === 0
            ? Effect.tryPromise({ try: () => Object.assign(vitest, { projects: selectedProjects }).start(filter), catch: (cause) => new Cause.UnknownError(cause, `vitest ${mode} over ${config} stops before it reports`) }).pipe(
                  Effect.catchIf(
                      ({ cause }) => isSharded && cause instanceof node.TestsNotFoundError,
                      () => Effect.succeed({ testModules: Array.empty<TestModule>(), unhandledErrors: Array.empty<unknown>() }),
                  ),
              )
            : Effect.fail(new Cause.UnknownError(unownedNames, `no Nx task owns Vitest projects ${unownedNames.join(', ')}`));
    }).pipe(Effect.onExit(() => Effect.tryPromise({ try: () => Object.assign(vitest, { projects: allProjects }).close(), catch: (cause) => new Cause.UnknownError(cause, `vitest close over ${config} fails`) })));
    const { tagsFilter, testNamePattern = '' } = vitest.config;
    const leavesOut = tagsFilter !== undefined || filter.some((path) => /:\d+$/v.test(path));
    const cases = testModules.flatMap((mod) =>
        Array.fromIterable(mod.children.allTests())
            .filter((testCase) => testCase.fullName.search(testNamePattern) >= 0)
            .flatMap((testCase) => {
                const result = testCase.result();
                return leavesOut && result.state === 'skipped' ? [] : [{ testCase, result }];
            })
            .map(({ testCase, result }) => {
                const prefix = `${mod.relativeModuleId} > ${testCase.fullName}`;
                const diagnostic = testCase.diagnostic();
                const flaky = diagnostic?.flaky === true ? 'Test passed after a retry' : undefined;
                const errors = result.state === 'failed' ? result.errors : [];
                const [refusal, benchmarkError] = Match.value(result).pipe(
                    Match.when({ state: 'skipped' }, ({ note }) => [note ?? 'Test skipped', note ?? 'benchmark was skipped'] as const),
                    Match.when({ state: 'pending' }, () => ['Test did not finish', 'benchmark did not finish'] as const),
                    Match.when({ state: 'failed' }, () => {
                        const message = benchmark ? errors.map((error) => Array.dedupe(causes(error).map(Struct.get('message'))).join(': ')).join('; ') : undefined;
                        return [flaky, message === '' ? 'benchmark failed' : message] as const;
                    }),
                    Match.orElse(() => [flaky, undefined] as const),
                );
                return { testCase, errors, refusal, benchmarkError, diagnostic, prefix, title: `FAIL ${mod.project.name} ${prefix}` };
            }),
    );
    const failures = [
        ...testModules.flatMap((mod) => [{ title: mod.relativeModuleId, errors: mod.errors() }, ...mod.children.allSuites().map((suite) => ({ title: `${mod.relativeModuleId} > ${suite.fullName}`, errors: suite.errors() }))].map(({ title, errors }) => ({ title: `FAIL ${mod.project.name} ${title}`, errors }))),
        ...cases,
    ].flatMap(({ title, errors }) => errors.map((error) => ({ message: error.message, text: [title, ...causes(error).map(({ stack, message }) => stack ?? message)].join('\n') })));
    const unhandledFailures = (vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : unhandledErrors).map((error) => ({ message: Error.isError(error) ? error.message : format(error), text: `unhandled error: ${format(error)}` }));
    const allFailures = [...failures, ...unhandledFailures];
    const refusals = [...(cases.length === 0 && !isSharded ? [`No ${benchmark ? 'benchmarks' : 'tests'} ran in ${config}`] : []), ...Array.flatMapNullishOr(cases, ({ title, refusal }) => (refusal === undefined ? undefined : `${title}\n${refusal}`))];
    const errorOutput = MutableRef.get(errorText);
    const terminalOutput = [errorOutput, ...allFailures.flatMap(({ message, text }) => (errorOutput.includes(message) ? [] : [text])), ...refusals].filter(String.isNonEmpty).join('\n');
    const span = UndefinedOr.makeReducer(Struct.makeCombiner({ startTime: Number.ReducerMin, endTime: Number.ReducerMax }));
    const times = cases.values().map(({ diagnostic }) => UndefinedOr.map(diagnostic, ({ startTime, duration }) => ({ startTime: Math.round(startTime), endTime: Math.round(startTime + duration) })));
    const measuredTests = benchmark ? cases : [];
    const benchmarks = measuredTests.flatMap(({ testCase, benchmarkError, prefix }): readonly (typeof Suite.Case.Type)[] => {
        const failedCase = (error: string, name = prefix) => ({ name, metrics: {}, error });
        return benchmarkError === undefined
            ? Result.match(decodeBenchMeta(testCase.meta()), {
                  onFailure: ({ message }) => [failedCase(message)],
                  onSuccess: ({ benchmarks: reported }) => {
                      const entries = testCase.benchmarks().flatMap((group) =>
                          group.tasks
                              .filter((task) => task.fromStore !== true)
                              .map((task) => {
                                  const meta = reported?.[task.name];
                                  const name = `${prefix} > ${group.name} > ${task.name}`;
                                  const metrics = { ...meta?.metrics, wall_ns: { samples: task.latency.samples?.map((ms) => ms * 1e6), unit: 'ns' } };
                                  return Result.getOrElse(decodeEntry({ name, metrics, ...(meta?.digest !== undefined && { digest: meta.digest }) }), ({ message }) => failedCase(message, name));
                              }),
                      );
                      return entries.length === 0 ? [failedCase('benchmark returned no measured tasks')] : entries;
                  },
              })
            : [failedCase(benchmarkError)];
    });
    const host = Option.getOrUndefined(Array.findFirst(measuredTests, ({ testCase }) => decodeHostMeta(testCase.meta()).pipe(Option.flatMapNullishOr(Struct.get('host')))));
    return { success: allFailures.length + refusals.length === 0 && testModules.every((mod) => mod.ok()), terminalOutput, ...(benchmark && { benchmarks, host: { platform, arch, ...host, toolchain: `node-${versions.node}-v8-${versions.v8}-vitest-${node.version}` } }), ...span.combineAll(times) };
});

const fork = Effect.fnUntraced(function* (request: typeof Request.Type, environment?: ChildProcess.CommandOptions['env']) {
    const processModule = yield* Effect.promise(() => import('effect/process'));
    const encodedRequest = yield* encodeRequest(request);
    const folder = dirname(resolve(request.root, request.config));
    const handle = yield* processModule.ChildProcess.make(process.execPath, [import.meta.filename], {
        cwd: folder,
        env: { NODE_ENV: process.env['NODE_ENV'] ?? 'test', PWD: folder, TEST: 'true', VITEST: 'true', ...environment },
        extendEnv: true,
        detached: false,
        stdin: Stream.succeed(serialize(encodedRequest)),
        stdout: 'inherit',
        stderr: 'inherit',
        additionalFds: { fd3: { type: 'output' } },
    });
    const [report, status] = yield* Effect.all([Stream.mkUint8Array(handle.getOutputFd(3)), handle.exitStatus], { concurrency: 'unbounded' });
    const termination = status._tag === 'Exited' ? status.code : status.signal;
    const exitMessage = termination === 0 ? undefined : `Vitest runner did not exit successfully (${termination})`;
    const outcome = yield* Effect.try({ try: (): unknown => deserialize(report), catch: (cause) => new Cause.UnknownError(cause, exitMessage ?? 'Vitest runner did not return a readable result') }).pipe(Effect.flatMap(decodeOutcome));
    return outcome.success && exitMessage !== undefined ? { ...outcome, success: false, terminalOutput: [outcome.terminalOutput, exitMessage].filter(String.isNonEmpty).join('\n') } : outcome;
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const runExecutor = Object.assign(
    (...call: ReturnType<typeof executor.batch<typeof Options>> extends (...call: infer Call extends readonly unknown[]) => unknown ? Call : never) => {
        const require: { (specifier: '@rasm/nx/executor'): { readonly executor: typeof executor }; (specifier: 'effect/process'): { readonly ChildProcessSpawner: typeof ChildProcessSpawner } } = createRequire(import.meta.url);
        const executorModule = require('@rasm/nx/executor');
        const processModule = require('effect/process');
        return executorModule.executor.batch(
            Options,
            (tasks, { root, taskGraph, parallel }) => {
                const workers = Semaphore.makeUnsafe(parallel);
                const tasksByWeight = Array.sortWith(
                    tasks.map((task) => ({ ...task, maxWorkers: Number.min(parallel, taskGraph?.tasks[task.id]?.weight ?? 1) })),
                    Struct.get('maxWorkers'),
                    Order.flip(Order.Number),
                );
                return Stream.fromIterable(tasksByWeight).pipe(
                    Stream.mapEffect(
                        ({ id, launch, options, maxWorkers }) => {
                            const [index, , count] = launch.shard;
                            const words = count > 1 ? [...options.__unparsed__, `--shard=${index}/${count}`] : options.__unparsed__;
                            const forkedRun = fork({ ...options, root, words, maxWorkers }).pipe(Effect.provideService(processModule.ChildProcessSpawner.ChildProcessSpawner, launch.spawner), Effect.catchCause(failure));
                            return Effect.all([Clock.currentTimeMillis, forkedRun, Clock.currentTimeMillis]).pipe(
                                workers.withPermits(maxWorkers),
                                Effect.map(([startTime, result, endTime]) => ({ task: id, result: { startTime, endTime, ...result } })),
                            );
                        },
                        { concurrency: 'unbounded', unordered: true },
                    ),
                );
            },
            Function.constTrue,
        )(...call);
    },
    { options: Options, fork },
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

if (import.meta.main) {
    Effect.tryPromise({ try: (): Promise<unknown> => bytes(process.stdin).then(deserialize), catch: (cause) => new Cause.UnknownError(cause, 'Failed to read Vitest input on stdin') }).pipe(
        Effect.flatMap(decodeRequest),
        Effect.flatMap(execute),
        Effect.catchCause(failure),
        Effect.flatMap((outcome) => Effect.promise(() => promisify(writeFile)(3, serialize(outcome)))),
        Effect.tapCause(Effect.logError),
        Effect.provideService(Logger.LogToStderr, true),
        Effect.runFork,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { runExecutor };
