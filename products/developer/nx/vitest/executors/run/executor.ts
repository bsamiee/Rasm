import { Buffer } from 'node:buffer';
import { writeFile } from 'node:fs';
import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { dirname, resolve } from 'node:path';
import process, { arch, platform, versions } from 'node:process';
import { buffer } from 'node:stream/consumers';
import { format, promisify } from 'node:util';
import { deserialize, serialize } from 'node:v8';
import { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Launch } from '@rasm/nx/launch';
import { Array, Cause, Clock, Effect, Logger, Match, Number, Option, Result, Schema, Semaphore, Stream, String, Struct, UndefinedOr } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { SerializedError } from 'vitest';
import type { CliOptions, parseCLI, TestCase, Vitest } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration relative to the workspace root, its folder the working directory' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Names of Vitest projects to run' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: 'Folder of test attachments, relative to the workspace root' }),
    benchmark: executor.defaulted(Schema.Boolean, false, 'Runs matching benchmark files instead of test files'),
});
const Entry = Suite.fields.benchmarks.value;
const Request = Schema.Struct({ ...Options.fields, root: Schema.String, words: Schema.Array(Schema.String), maxWorkers: Schema.Int.check(Schema.isGreaterThan(0)) });
const Outcome = Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, ...Struct.Record(['startTime', 'endTime'], Schema.optionalKey(Schema.Finite)), benchmarks: Entry.pipe(Schema.Array, Schema.optionalKey), host: Suite.fields.host });
const decodeHostMeta = Schema.decodeUnknownOption(Schema.Struct({ host: Suite.fields.host }));
const decodeBenchMeta = Schema.decodeUnknownResult(Schema.Struct({ benchmarks: Schema.optionalKey(Schema.Record(Schema.String, Entry.mapFields(Struct.pick(['metrics', 'digest'])))) }));
const decodeEntry = Schema.decodeUnknownResult(Entry);
const decodePlatforms = Schema.decodeUnknownOption(Schema.Array(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const causes = (error: SerializedError): readonly SerializedError[] => [error, ...Array.fromNullishOr(error.cause).flatMap(causes)];
const titled = ({ project, module, fullName }: TestCase): string => `${project.name} ${module.relativeModuleId} > ${fullName}`;
const failure = (cause: Cause.Cause<unknown>) => Effect.succeed({ success: false, terminalOutput: Cause.pretty(cause) });

const execute = Effect.fnUntraced(function* ({ root, words, maxWorkers, config, attachmentsDir, projects, benchmark }: typeof Request.Type) {
    const mode = benchmark ? 'bench' : 'run';
    const entry = resolve(root, config);
    const require: (specifier: 'vitest/node') => { readonly createVitest: (options: CliOptions) => Promise<Vitest>; readonly parseCLI: typeof parseCLI; readonly version: string } = createRequire(entry);
    const { node, filter, options } = yield* Effect.try({
        try: () => {
            const loaded = require('vitest/node');
            return { node: loaded, ...loaded.parseCLI(['vitest', mode, ...words]) };
        },
        catch: (cause) => new Cause.UnknownError(cause, `${config} does not prepare Vitest`),
    });
    const named = new Set(projects);
    const vitest = yield* Effect.tryPromise({
        try: () =>
            node.createVitest({
                ...options,
                configLoader: 'native',
                bail: 0,
                retry: 0,
                passWithNoTests: false,
                allowOnly: false,
                update: 'none',
                config: entry,
                watch: false,
                ...(benchmark && { benchmarkOnly: true, coverage: { enabled: false } }),
                project: [...named].filter(String.isNonEmpty).flatMap((name) => (benchmark ? [name, `${name} (bench)`] : [name])),
                ...(attachmentsDir !== undefined && { attachmentsDir: resolve(root, attachmentsDir) }),
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${config} does not start Vitest`),
    });
    const parents = new Map(vitest.config.resolvedProjects.flatMap(({ hidden, viteConfig, projectConfig }) => (hidden === true ? [[viteConfig, projectConfig.name] as const] : [])));
    const attached = vitest.projects;
    const selected = attached.filter(({ config: projectConfig }) => projectConfig.benchmark.enabled === benchmark);
    const unowned = selected
        .filter((project) => !named.has(parents.get(project.viteConfig) ?? (project.config.benchmark.enabled ? project.serializedConfig.benchmark.projectName : project.name)))
        .map(Struct.get('name'))
        .toSorted();
    yield* Effect.forEach(
        [vitest, ...selected],
        ({ config: resolved }) =>
            Effect.sync(() => {
                Object.assign(resolved, { maxWorkers: Number.min(resolved.maxWorkers, maxWorkers) });
                Object.assign(resolved.benchmark, benchmark && { retainSamples: true });
            }),
        { discard: true },
    );
    const { testModules, unhandledErrors } = yield* (
        unowned.length === 0
            ? Effect.tryPromise({ try: () => Object.assign(vitest, { projects: selected }).start(filter), catch: (cause) => new Cause.UnknownError(cause, `vitest ${mode} over ${config} stops before it reports`) })
            : Effect.fail(new Cause.UnknownError(unowned, `no Nx task owns Vitest projects ${unowned.join(', ')}`))
    ).pipe(Effect.onExit(() => Effect.tryPromise({ try: () => Object.assign(vitest, { projects: attached }).close(), catch: (cause) => new Cause.UnknownError(cause, `vitest close over ${config} fails`) })));
    const cases = testModules.flatMap((mod) => Array.fromIterable(mod.children.allTests()));
    const alike = Map.groupBy(
        cases.filter((testCase) => testCase.result().state === 'failed'),
        (testCase) => (testCase.result().errors ?? []).flatMap(causes).map(Struct.get('message')).join('\n'),
    );
    const first = new Map(alike.values().flatMap(([origin, ...others]) => others.flatMap((testCase) => Array.fromNullishOr(origin).map((shared) => [testCase, shared] as const))));
    const lines = [
        ...(cases.length === 0 ? [`No ${benchmark ? 'benchmarks' : 'tests'} ran in ${config}`] : []),
        ...testModules.flatMap((mod) =>
            [{ title: mod.relativeModuleId, errors: mod.errors() }, ...mod.children.allSuites().map((suite) => ({ title: `${mod.relativeModuleId} > ${suite.fullName}`, errors: suite.errors() }))].flatMap(({ title, errors }) =>
                errors.map((error) => [`FAIL ${mod.project.name} ${title}`, ...causes(error).map(({ stack, message }) => stack ?? message)].join('\n')),
            ),
        ),
        ...cases.flatMap((testCase) => {
            const result = testCase.result();
            const title = `FAIL ${titled(testCase)}`;
            return Match.value(result).pipe(
                Match.when({ state: 'skipped' }, ({ note }) => [[title, note ?? 'Test skipped'].join('\n')]),
                Match.when({ state: 'pending' }, () => [`${title}\nTest did not finish`]),
                Match.when({ state: 'failed' }, ({ errors }) => [[title, ...UndefinedOr.match(first.get(testCase), { onDefined: (origin) => [`Same cause as ${titled(origin)}`], onUndefined: () => errors.flatMap(causes).map(({ stack, message }) => stack ?? message) })].join('\n')]),
                Match.orElse(() => (testCase.diagnostic()?.flaky === true ? [`${title}\nTest passed after a retry`] : [])),
            );
        }),
        ...(vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : unhandledErrors).map((error) => `unhandled error: ${format(error)}`),
    ];
    const span = UndefinedOr.makeReducer(Struct.makeCombiner({ startTime: Number.ReducerMin, endTime: Number.ReducerMax }));
    const times = cases.values().map((testCase) => UndefinedOr.map(testCase.diagnostic(), ({ startTime, duration }) => ({ startTime: Math.round(startTime), endTime: Math.round(startTime + duration) })));
    const measuredTests = benchmark ? cases : [];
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
                                        : [{ name: `${prefix} > ${benchGroup.name} > ${benchTask.name}`, metrics: { ...reported?.metrics, wall_ns: { samples: benchTask.latency.samples?.map((ms) => ms * 1e6), unit: 'ns' } }, ...(reported?.digest !== undefined && { digest: reported.digest }) }];
                                }),
                            ),
                            { onEmpty: () => failed('benchmark returned no measured tasks'), onNonEmpty: (entries) => entries.map((item) => Result.getOrElse(decodeEntry(item), ({ message }) => ({ name: item.name, metrics: {}, error: message }))) },
                        ),
                }),
            ),
        );
    });
    const host = Option.getOrUndefined(Array.findFirst(measuredTests, (testCase) => decodeHostMeta(testCase.meta()).pipe(Option.flatMapNullishOr(Struct.get('host')))));
    return { success: lines.length === 0 && testModules.every((mod) => mod.ok()), terminalOutput: lines.join('\n'), ...(benchmark && { benchmarks, host: { platform, arch, ...host, toolchain: `node-${versions.node}-v8-${versions.v8}-vitest-${node.version}` } }), ...span.combineAll(times) };
});

const fork = Effect.fnUntraced(function* (request: typeof Request.Type, environment?: ChildProcess.CommandOptions['env']) {
    const encoded = yield* Schema.encodeEffect(Request)(request);
    const folder = dirname(resolve(request.root, request.config));
    const handle = yield* ChildProcess.make(process.execPath, [import.meta.filename], {
        cwd: folder,
        env: { NODE_ENV: process.env['NODE_ENV'] ?? 'test', PWD: folder, TEST: 'true', VITEST: 'true', ...environment },
        extendEnv: true,
        detached: false,
        stdin: Stream.succeed(serialize(encoded)),
        stdout: 'inherit',
        stderr: 'inherit',
        additionalFds: { fd3: { type: 'output' } },
    });
    const [chunks, status] = yield* Effect.all([Stream.runCollect(handle.getOutputFd(3)), handle.exitStatus], { concurrency: 'unbounded' });
    const exited = status._tag === 'Exited' && status.code === 0;
    const exitMessage = `Vitest runner did not exit successfully (${status._tag === 'Exited' ? status.code : status.signal})`;
    const outcome = yield* Effect.try({ try: (): unknown => deserialize(Buffer.concat(chunks)), catch: (cause) => new Cause.UnknownError(cause, exited ? 'Vitest runner did not return a readable result' : exitMessage) }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Outcome)));
    return exited || !outcome.success ? outcome : { ...outcome, success: false, terminalOutput: exitMessage };
}, Effect.scoped);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const run = Object.assign(
    executor
        .batch(Options.annotate({ description: 'Runs each Nx task in its own Vitest process, on as many workers as its weight' }), (tasks, { root, taskGraph }) => {
            const cores = availableParallelism();
            const workers = Semaphore.makeUnsafe(cores);
            return Stream.fromIterable(tasks).pipe(
                Stream.mapEffect(
                    ({ id, launch, options, project }) => {
                        const maxWorkers = Number.min(cores, taskGraph?.tasks[id]?.weight ?? 1);
                        const forked = decodePlatforms(project.data.metadata?.['platforms']).pipe(
                            Option.getOrElse(() => [platform]),
                            Effect.succeed,
                            Effect.filterOrFail(
                                (platforms) => platforms.includes(platform),
                                (platforms) => NxError.of({ _tag: 'Unsupported', expected: platforms.join(', '), actual: platform }, project.name),
                            ),
                            Effect.andThen(fork({ ...options, root, words: options.__unparsed__, maxWorkers })),
                            Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, launch.spawner),
                            Effect.catchCause(failure),
                        );
                        return Effect.all([Clock.currentTimeMillis, forked, Clock.currentTimeMillis]).pipe(
                            workers.withPermits(maxWorkers),
                            Effect.map(([startTime, result, endTime]) => ({ task: id, result: { startTime, endTime, ...result } })),
                        );
                    },
                    { concurrency: 'unbounded', unordered: true },
                ),
            );
        })
        .with(Launch),
    { fork },
);

if (import.meta.main) {
    Effect.tryPromise({ try: (): Promise<unknown> => buffer(process.stdin).then(deserialize), catch: (cause) => new Cause.UnknownError(cause, 'Failed to read Vitest input on stdin') }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Request)),
        Effect.flatMap(execute),
        Effect.catchCause(failure),
        Effect.flatMap((outcome) => Effect.promise(() => promisify(writeFile)(3, serialize(outcome)))),
        Effect.tapCause(Effect.logError),
        Effect.provideService(Logger.LogToStderr, true),
        Effect.runFork,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
