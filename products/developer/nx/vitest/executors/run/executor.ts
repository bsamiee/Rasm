import { Buffer } from 'node:buffer';
import { writeFile } from 'node:fs';
import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { dirname, resolve } from 'node:path';
import process, { arch, platform, versions } from 'node:process';
import { buffer } from 'node:stream/consumers';
import { format, promisify } from 'node:util';
import { deserialize, serialize } from 'node:v8';
import { hashObject, parseExecutor } from '@nx/devkit/internal';
import { Suite } from '@rasm/benchmark/suite';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Effect, Exit, Formatter, Function, Logger, Match, Number, Option, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { ChildProcess } from 'effect/process';
import type { SerializedError } from 'vitest';
import type { CliOptions, parseCLI, TestRunResult, TestsNotFoundError, Vitest } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration relative to the workspace root, its folder the working directory' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Names of Vitest projects to run' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: 'Folder of test attachments, relative to the workspace root' }),
    benchmark: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Runs matching benchmark files instead of test files' }),
});
const Entry = Suite.fields.benchmarks.value;
const Request = Schema.Struct({ root: Schema.String, words: Schema.Array(Schema.String), maxWorkers: Schema.optionalKey(Schema.Int), benchmarkArtifacts: Schema.optionalKey(Schema.Boolean), group: Schema.NonEmptyArray(Schema.Struct({ id: Schema.String, options: Options })) });
const Outcome = Schema.Union([
    Schema.Struct({
        ok: Schema.Literal(true),
        results: Schema.Array(Schema.Struct({ task: Schema.String, result: Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, ...Struct.Record(['startTime', 'endTime'], Schema.optionalKey(Schema.Finite)), benchmarks: Entry.pipe(Schema.Array, Schema.optionalKey), host: Suite.fields.host }) })),
    }),
    Schema.Struct({ ok: Schema.Literal(false), error: Schema.String }),
]);
const decodeHostMeta = Schema.decodeUnknownOption(Schema.Struct({ host: Suite.fields.host }));
const decodeBenchMeta = Schema.decodeUnknownResult(Schema.Struct({ benchmarks: Schema.optionalKey(Schema.Record(Schema.String, Entry.mapFields(Struct.pick(['metrics', 'digest'])))) }));
const decodeEntry = Schema.decodeUnknownResult(Entry);

// --- [OPERATIONS] ----------------------------------------------------------------------

const causes = (error: SerializedError): readonly SerializedError[] => [error, ...Array.fromNullishOr(error.cause).flatMap(causes)];

const runGroup = Effect.fnUntraced(
    function* ({ root, words, maxWorkers, group, benchmarkArtifacts = false }: typeof Request.Type) {
        const { config, attachmentsDir, benchmark = false } = Array.headNonEmpty(group).options;
        const { mode, kind, variants, overrides } = benchmark ? { mode: 'bench', kind: 'benchmark', variants: ['', ' (bench)'], overrides: { benchmarkOnly: true, coverage: { enabled: false } } } : { mode: 'run', kind: 'test', variants: [''], overrides: {} };
        const entry = resolve(root, config);
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                const stated = { NODE_ENV: process.env['NODE_ENV'] ?? 'test', PWD: dirname(entry), TEST: 'true', VITEST: 'true' };
                const saved = { cwd: process.cwd(), exitCode: process.exitCode, env: Record.map(stated, (_, key) => process.env[key]) };
                process.chdir(stated.PWD);
                Object.assign(process.env, stated);
                process.exitCode = undefined;
                return saved;
            }),
            (saved) =>
                Effect.sync(() => {
                    process.chdir(saved.cwd);
                    process.exitCode = saved.exitCode;
                    Struct.keys(saved.env).forEach((key) => {
                        Reflect.deleteProperty(process.env, key);
                    });
                    Object.assign(process.env, Record.filter(saved.env, Predicate.isNotUndefined));
                }),
        );
        const require: (specifier: 'vitest/node') => { readonly createVitest: (options: CliOptions & { readonly benchmarkOnly?: boolean }) => Promise<Vitest>; readonly parseCLI: typeof parseCLI; readonly TestsNotFoundError: typeof TestsNotFoundError; readonly version: string } = createRequire(entry);
        const { node, filter, options } = yield* Effect.try({
            try: () => {
                const loaded = require('vitest/node');
                return { node: loaded, ...loaded.parseCLI(['vitest', mode, ...words]) };
            },
            catch: (cause) => new Cause.UnknownError(cause, `${config} does not prepare Vitest`),
        });
        const named = new Map(group.flatMap((task) => task.options.projects.map((name) => [name, task] as const)));
        const vitest = yield* Effect.tryPromise({
            try: () =>
                node.createVitest({
                    configLoader: 'native',
                    ...(maxWorkers !== undefined && { maxWorkers }),
                    ...options,
                    allowOnly: false,
                    update: 'none',
                    config: entry,
                    watch: false,
                    ...overrides,
                    ...(benchmark && { benchmark: { ...options.benchmark, retainSamples: true } }),
                    project: [...named.keys()].flatMap((name) => (String.isNonEmpty(name) ? variants.map((variant) => `${name}${variant}`) : [])),
                    ...(group.length === 1 && attachmentsDir !== undefined && { attachmentsDir: resolve(root, attachmentsDir) }),
                }),
            catch: (cause) => new Cause.UnknownError(cause, `${config} does not start Vitest`),
        });
        const parents = new Map(vitest.config.resolvedProjects.flatMap(({ hidden, viteConfig, projectConfig }) => (hidden === true ? [[viteConfig, projectConfig.name] as const] : [])));
        const owners = new Map(vitest.projects.map((project) => [project, named.get(parents.get(project.viteConfig) ?? (project.config.benchmark.enabled ? project.serializedConfig.benchmark.projectName : project.name))]));
        owners.forEach((owner, project) => {
            Object.assign(project.config.benchmark, benchmark ? { retainSamples: true } : {});
            Object.assign(
                project.config,
                UndefinedOr.map(owner?.options.attachmentsDir, (folder) => ({ attachmentsDir: resolve(root, folder) })),
            );
        });
        const unowned = vitest.projects.flatMap((project) => (owners.get(project) === undefined ? [project.name] : [])).toSorted();
        const { testModules, unhandledErrors } = yield* (
            unowned.length === 0 ? Effect.tryPromise({ try: () => vitest.start(filter), catch: (cause) => new Cause.UnknownError(cause, `vitest ${mode} over ${config} stops before it reports`) }) : Effect.fail(new Cause.UnknownError(unowned, `no Nx task owns Vitest projects ${unowned.join(', ')}`))
        ).pipe(
            Effect.catchIf(
                ({ cause }) => cause instanceof node.TestsNotFoundError,
                () => Effect.succeed<TestRunResult>({ testModules: [], unhandledErrors: [] }),
            ),
            Effect.onExit(() => Effect.tryPromise({ try: () => vitest.close(), catch: (cause) => new Cause.UnknownError(cause, `vitest close over ${config} fails`) })),
        );
        const reports = [
            ...testModules.flatMap((mod) =>
                [
                    { title: mod.relativeModuleId, errors: mod.errors() },
                    ...mod.children.allSuites().map((suite) => ({ title: `${mod.relativeModuleId} > ${suite.fullName}`, errors: suite.errors() })),
                    ...mod.children.allTests('failed').map((testCase) => ({ title: `${mod.relativeModuleId} > ${testCase.fullName}`, errors: testCase.result().errors ?? [] })),
                ].flatMap(({ title, errors }) => errors.map((error) => ({ mod, said: [`FAIL ${mod.project.name} ${title}`, ...causes(error).map(({ stack, message }) => stack ?? message)].join('\n') }))),
            ),
            ...(vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : unhandledErrors).map((error) => ({ mod: testModules.find(({ moduleId }) => Predicate.hasProperty(error, 'VITEST_TEST_PATH') && error.VITEST_TEST_PATH === moduleId), said: `unhandled error: ${format(error)}` })),
        ];
        const failures = Array.match(reports, {
            onEmpty: () => (process.exitCode !== undefined && process.exitCode !== 0 && process.exitCode !== '0' ? [{ mod: undefined, said: `vitest ${mode} over ${config} sets exit code ${process.exitCode} with no test failing, as a run-level check failed` }] : []),
            onNonEmpty: Function.identity,
        });
        const span = UndefinedOr.makeReducer(Struct.makeCombiner({ startTime: Number.ReducerMin, endTime: Number.ReducerMax }));
        const modules = Map.groupBy(testModules, ({ project }) => owners.get(project));
        return group.map((task) => {
            const own = modules.get(task) ?? [];
            const lines = [...(own.length > 0 || vitest.config.passWithNoTests ? [] : [`no ${kind} module of ${task.id} ran`]), ...failures.flatMap(({ mod, said }) => (mod === undefined || owners.get(mod.project) === task ? [said] : []))];
            const times = own
                .values()
                .flatMap((mod) => mod.children.allTests())
                .map((testCase) => UndefinedOr.map(testCase.diagnostic(), ({ startTime, duration }) => ({ startTime: Math.round(startTime), endTime: Math.round(startTime + duration) })));
            const measuredTests = benchmark ? own.flatMap((mod) => Array.fromIterable(mod.children.allTests())) : [];
            const benchmarks = measuredTests.flatMap((testCase): Suite['benchmarks'] => {
                const prefix = `${testCase.module.relativeModuleId} > ${testCase.fullName}`;
                const failed = (error: string) => [{ name: prefix, metrics: {}, error }];
                return Match.value(testCase.result()).pipe(
                    Match.withReturnType<Suite['benchmarks']>(),
                    Match.when({ state: 'failed' }, ({ errors }) => failed(errors.map((error) => Array.dedupe(causes(error).map(Struct.get('message'))).join(': ')).join('; ') || 'benchmark failed')),
                    Match.when({ state: 'skipped' }, ({ note }) => [{ name: prefix, metrics: {}, skipped: true, ...(note !== undefined && { skipReason: note }) }]),
                    Match.when({ state: 'pending' }, () => failed('benchmark did not finish')),
                    Match.orElse(() =>
                        Result.match(decodeBenchMeta(testCase.meta()), {
                            onFailure: ({ message }) => failed(message),
                            onSuccess: (meta) =>
                                Array.match(
                                    testCase.benchmarks().flatMap((benchGroup) =>
                                        benchGroup.tasks.flatMap((benchTask) => {
                                            const reported = meta.benchmarks?.[benchTask.name];
                                            return benchTask.fromStore === true
                                                ? []
                                                : [
                                                      {
                                                          name: benchmarkArtifacts ? benchTask.name : `${prefix} > ${benchGroup.name} > ${benchTask.name}`,
                                                          metrics: benchmarkArtifacts ? {} : { ...reported?.metrics, wall_ns: { samples: benchTask.latency.samples?.map((ms) => ms * 1e6), unit: 'ns' } },
                                                          ...(reported?.digest !== undefined && { digest: reported.digest }),
                                                      },
                                                  ];
                                        }),
                                    ),
                                    { onEmpty: () => failed('benchmark returned no measured tasks'), onNonEmpty: (entries) => entries.map((item) => Result.getOrElse(decodeEntry(item), ({ message }) => ({ name: item.name, metrics: {}, error: message }))) },
                                ),
                        }),
                    ),
                );
            });
            const host = Option.getOrUndefined(Array.findFirst(measuredTests, (testCase) => decodeHostMeta(testCase.meta()).pipe(Option.flatMapNullishOr(Struct.get('host')))));
            return { task: task.id, result: { success: lines.length === 0 && own.every((mod) => mod.ok()), terminalOutput: lines.join('\n'), ...(benchmark && { benchmarks, host: { platform, arch, ...host, toolchain: `node-${versions.node}-v8-${versions.v8}-vitest-${node.version}` } }), ...span.combineAll(times) } };
        });
    },
    Effect.scoped,
    Effect.matchCause({ onFailure: (cause) => ({ ok: false as const, error: Cause.pretty(cause) }), onSuccess: (results) => ({ ok: true as const, results }) }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const fork = Effect.fnUntraced(function* (request: typeof Request.Type, environment?: Record.ReadonlyRecord<string, string>) {
    const encoded = yield* Schema.encodeEffect(Request)(request);
    return yield* ChildProcess.make(process.execPath, [import.meta.filename], { env: { ...process.env, ...environment }, detached: false, stdin: Stream.succeed(serialize(encoded)), stdout: 'inherit', stderr: 'inherit', additionalFds: { fd3: { type: 'output' } } }).pipe(
        Effect.flatMap((handle) =>
            Effect.zipWith(
                handle.getOutputFd(3).pipe(Stream.runCollect),
                handle.exitStatus.pipe(
                    Effect.filterOrFail(
                        (status) => status._tag === 'Exited' && status.code === 0,
                        (status) => new Cause.UnknownError(status, 'Vitest runner did not exit successfully'),
                    ),
                ),
                (chunks) => chunks,
                { concurrent: true },
            ),
        ),
        Effect.flatMap((chunks) => Effect.try({ try: (): unknown => deserialize(Buffer.concat(chunks)), catch: (cause) => new Cause.UnknownError(cause, 'Vitest runner did not return a readable result') })),
        Effect.flatMap(Schema.decodeUnknownEffect(Outcome)),
    );
}, Effect.scoped);

const run = Object.assign(
    executor.batch(Options.annotate({ description: 'Runs Vitest over configured projects (batched for test targets, serial for browser and benchmark targets), an error no project owns failing each task' }), (tasks, { root, target }) => {
        const browser = target?.executor !== undefined && parseExecutor(target.executor)[1] === 'browser';
        const groups = Record.values(Array.groupBy(tasks, ({ options }) => hashObject(Struct.omit(options, ['projects', 'attachmentsDir']))));
        const maxWorkers = groups.length > 1 ? Number.max(1, Math.floor(availableParallelism() / groups.length)) : undefined;
        const inProcess = groups.length === 1 && !browser && process.env['VITEST'] !== 'true';
        return Stream.fromIterable(groups).pipe(
            Stream.mapEffect(
                Effect.fnUntraced(function* (group) {
                    const request = { root, words: Array.headNonEmpty(group).options.__unparsed__, group, ...(maxWorkers !== undefined && { maxWorkers }) };
                    const [startTime, exit, endTime] = yield* Effect.all([Clock.currentTimeMillis, Effect.exit(inProcess ? runGroup(request) : fork(request)), Clock.currentTimeMillis]);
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
    }),
    { fork },
);

[true]
    .filter(() => import.meta.main)
    .forEach(() => {
        Effect.tryPromise({ try: (): Promise<unknown> => buffer(process.stdin).then(deserialize), catch: (cause) => new Cause.UnknownError(cause, 'Failed to read Vitest batch input on stdin') }).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(Request)),
            Effect.matchCauseEffect({ onFailure: (cause) => Effect.succeed({ ok: false, error: Cause.pretty(cause) }), onSuccess: runGroup }),
            Effect.flatMap((outcome) => Effect.promise(() => promisify(writeFile)(3, serialize(outcome)))),
            Effect.ignoreCause({ log: 'Error' }),
            Effect.provideService(Logger.LogToStderr, true),
            Effect.runFork,
        );
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
