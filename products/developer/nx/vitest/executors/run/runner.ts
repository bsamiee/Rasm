import { writeFile } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, resolve } from 'node:path';
import process, { arch, env, platform, versions } from 'node:process';
import { buffer } from 'node:stream/consumers';
import { format, promisify } from 'node:util';
import { deserialize, serialize } from 'node:v8';
import { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Cause, Effect, Function, Logger, Number, Option, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import type { CliOptions, parseCLI, TestRunResult, TestsNotFoundError, Vitest } from 'vitest/node';
import { decodeBenchmarks } from '#/executors/bench/decode';
import { Request } from '#/executors/run/request';

// --- [MODELS] --------------------------------------------------------------------------

const decodeHostMeta = Schema.decodeUnknownOption(Schema.Struct({ host: Suite.fields.host }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runGroup = Effect.fnUntraced(
    function* ({ root, words, maxWorkers, group, benchmarkArtifacts = false }: Request) {
        const { config, attachmentsDir, benchmark = false } = Array.headNonEmpty(group).options;
        const { mode, kind, variants, overrides } = benchmark ? { mode: 'bench', kind: 'benchmark', variants: ['', ' (bench)'], overrides: { benchmarkOnly: true, coverage: { enabled: false } } } : { mode: 'run', kind: 'test', variants: [''], overrides: {} };
        const entry = resolve(root, config);
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                const stated = { NODE_ENV: env['NODE_ENV'] ?? 'test', PWD: dirname(entry), TEST: 'true', VITEST: 'true' };
                const saved = { cwd: process.cwd(), exitCode: process.exitCode, env: Record.map(stated, (_, key) => env[key]) };
                process.chdir(stated.PWD);
                Object.assign(env, stated);
                process.exitCode = undefined;
                return saved;
            }),
            (saved) =>
                Effect.sync(() => {
                    process.chdir(saved.cwd);
                    process.exitCode = saved.exitCode;
                    Struct.keys(saved.env).forEach((key) => {
                        Reflect.deleteProperty(env, key);
                    });
                    Object.assign(env, Record.filter(saved.env, Predicate.isNotUndefined));
                }),
        );
        const require: (specifier: 'vitest/node') => {
            readonly createVitest: (options: CliOptions & { readonly benchmarkOnly?: boolean }) => Promise<Vitest>;
            readonly parseCLI: typeof parseCLI;
            readonly TestsNotFoundError: typeof TestsNotFoundError;
            readonly version: string;
        } = createRequire(entry);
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
                    project: [...named.keys()].filter(String.isNonEmpty).flatMap((name) => variants.map((variant) => `${name}${variant}`)),
                    ...(group.length === 1 && attachmentsDir !== undefined && { attachmentsDir: resolve(root, attachmentsDir) }),
                }),
            catch: (cause) => new Cause.UnknownError(cause, `${config} does not start Vitest`),
        });
        const parents = new Map(vitest.config.resolvedProjects.filter(({ hidden }) => hidden === true).map(({ viteConfig, projectConfig }) => [viteConfig, projectConfig.name]));
        const owners = new Map(vitest.projects.map((project) => [project, named.get(parents.get(project.viteConfig) ?? (project.config.benchmark.enabled ? project.serializedConfig.benchmark.projectName : project.name))]));
        owners.forEach((owner, project) => {
            Object.assign(project.config.benchmark, benchmark ? { retainSamples: true } : {});
            Object.assign(
                project.config,
                UndefinedOr.map(owner?.options.attachmentsDir, (folder) => ({ attachmentsDir: resolve(root, folder) })),
            );
        });
        const unowned = vitest.projects.flatMap((project) => (owners.get(project) === undefined ? [project.name] : [])).sort();
        const start =
            unowned.length === 0
                ? Effect.tryPromise({
                      try: () => vitest.start(filter),
                      catch: (cause) => new Cause.UnknownError(cause, `vitest ${mode} over ${config} stops before it reports`),
                  })
                : Effect.fail(new Cause.UnknownError(unowned, `no Nx task owns Vitest projects ${unowned.join(', ')}`));
        const { testModules, unhandledErrors } = yield* start.pipe(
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
                ].flatMap(({ title, errors }) => errors.map(({ stack, message }) => ({ mod, said: `FAIL ${mod.project.name} ${title}\n${stack ?? message}` }))),
            ),
            ...(vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : unhandledErrors).map((error) => ({
                mod: testModules.find(({ moduleId }) => Predicate.hasProperty(error, 'VITEST_TEST_PATH') && error.VITEST_TEST_PATH === moduleId),
                said: `unhandled error: ${format(error)}`,
            })),
        ];
        const failures = Array.match(reports, {
            onEmpty: () => Array.filter([process.exitCode], Predicate.isTruthy).map((code) => ({ mod: undefined, said: `vitest ${mode} over ${config} sets exit code ${code} with no test failing, as a run-level check failed` })),
            onNonEmpty: Function.identity,
        });
        const span = UndefinedOr.makeReducer(Struct.makeCombiner({ startTime: Number.ReducerMin, endTime: Number.ReducerMax }));
        const modules = Map.groupBy(testModules, ({ project }) => owners.get(project));
        return group.map((task) => {
            const own = modules.get(task) ?? [];
            const lines = [...(own.length > 0 || vitest.config.passWithNoTests ? [] : [`no ${kind} module of ${task.id} ran`]), ...failures.filter(({ mod }) => mod === undefined || owners.get(mod.project) === task).map(Struct.get('said'))];
            const times = own
                .values()
                .flatMap((mod) => mod.children.allTests())
                .map((testCase) => UndefinedOr.map(testCase.diagnostic(), ({ startTime, duration }) => ({ startTime: Math.round(startTime), endTime: Math.round(startTime + duration) })));
            const measuredTests = benchmark ? own.flatMap((mod) => Array.fromIterable(mod.children.allTests())) : [];
            const benchmarks = measuredTests.flatMap((testCase) => decodeBenchmarks(testCase, benchmarkArtifacts));
            const host = Option.getOrUndefined(Array.findFirst(measuredTests, (testCase) => decodeHostMeta(testCase.meta()).pipe(Option.flatMapNullishOr(Struct.get('host')))));
            return {
                task: task.id,
                result: {
                    success: lines.length === 0 && own.every((mod) => mod.ok()),
                    terminalOutput: lines.join('\n'),
                    ...(benchmark && { benchmarks, host: { platform, arch, ...host, toolchain: `node-${versions.node}-v8-${versions.v8}-vitest-${node.version}` } }),
                    ...span.combineAll(times),
                },
            };
        });
    },
    Effect.scoped,
    Effect.matchCause({ onFailure: (cause) => ({ ok: false as const, error: Cause.pretty(cause) }), onSuccess: (results) => ({ ok: true as const, results }) }),
);

if (import.meta.main) {
    Effect.tryPromise({
        try: (): Promise<unknown> => buffer(process.stdin).then(deserialize),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to read Vitest batch input on stdin'),
    }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Request)),
        Effect.matchCauseEffect({ onFailure: (cause) => Effect.succeed({ ok: false, error: Cause.pretty(cause) }), onSuccess: runGroup }),
        Effect.flatMap((outcome) => Effect.promise(() => promisify(writeFile)(3, serialize(outcome)))),
        Effect.ignoreCause({ log: 'Error' }),
        Effect.provideService(Logger.LogToStderr, true),
        Effect.runFork,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { runGroup };
