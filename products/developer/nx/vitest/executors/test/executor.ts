import { createWriteStream } from 'node:fs';
import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { dirname, relative, resolve } from 'node:path';
import process, { env } from 'node:process';
import { text } from 'node:stream/consumers';
import { normalizePath } from '@nx/devkit';
import { findProjectForPath, hashObject, parseExecutor } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Clock, Effect, Exit, Formatter, Function, Number, Option, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { ChildProcess } from 'effect/process';
import type { CliOptions, parseCLI, TestModule, TestRunResult, TestsNotFoundError, Vitest } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    config: Schema.String.annotate({ description: 'Vitest configuration relative to the workspace root, its folder the working directory' }),
    projects: Schema.Array(Schema.String).annotate({ description: 'Names of Vitest projects to run' }),
    attachmentsDir: Schema.optionalKey(Schema.String).annotate({ description: 'Folder of test attachments, relative to the workspace root' }),
    benchmark: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Runs matching benchmark files instead of test files' }),
}).annotate({
    description: 'Runs Vitest over configured projects (batched for test targets, serial for browser and benchmark targets), an error no project owns failing each task',
});

const Run = Schema.fromJsonString(
    Schema.Struct({
        root: Schema.String,
        words: Schema.Array(Schema.String),
        group: Schema.NonEmptyArray(
            Schema.Struct({
                id: Schema.String,
                options: Schema.toType(Options),
                project: Schema.Struct({ data: Schema.Struct({ root: Schema.String }) }),
            }),
        ),
    }),
);

const Outcome = Schema.Exit(
    Schema.Array(
        Schema.Struct({
            task: Schema.String,
            result: Schema.Struct({
                success: Schema.Boolean,
                terminalOutput: Schema.String,
                startTime: Schema.optionalKey(Schema.Finite),
                endTime: Schema.optionalKey(Schema.Finite),
            }),
        }),
    ),
    Schema.ErrorInstance(),
    Schema.Defect(),
).pipe(Schema.toCodecJson, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorReason = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const moduleErrors = (mod: TestModule, ownerId: string | undefined) => [
    ...mod.errors().map(({ stack, message }) => ({ by: ownerId, said: `FAIL ${mod.project.name} ${mod.relativeModuleId}\n${stack ?? message}` })),
    ...[...mod.children.allSuites()].flatMap((suite) => suite.errors().map(({ stack, message }) => ({ by: ownerId, said: `FAIL ${mod.project.name} ${mod.relativeModuleId} > ${suite.fullName}\n${stack ?? message}` }))),
    ...[...mod.children.allTests('failed')].flatMap((testCase) => (testCase.result().errors ?? []).map(({ stack, message }) => ({ by: ownerId, said: `FAIL ${mod.project.name} ${mod.relativeModuleId} > ${testCase.fullName}\n${stack ?? message}` }))),
];

const moduleTimes = (mod: TestModule): readonly number[] =>
    [...mod.children.allTests()].flatMap((testCase) => {
        const diagnostic = testCase.diagnostic();
        return diagnostic === undefined ? [] : [diagnostic.startTime, diagnostic.startTime + diagnostic.duration];
    });

const selectProjects = (projects: readonly string[], benchmark: boolean): readonly string[] => (benchmark ? projects.filter(String.isNonEmpty).flatMap((name) => [name, `${name} (bench)`]) : [...projects]);

const resolveBenchOwner = (project: Vitest['projects'][number], byProjectName: ReadonlyMap<string, string>): string | undefined => {
    const baseName = Option.fromUndefinedOr(Predicate.hasProperty(project.config.benchmark, 'projectName') && Predicate.isString(project.config.benchmark.projectName) ? project.config.benchmark.projectName : undefined);
    const browserSuffix = project.config.browser.enabled && project.config.browser.name !== '' ? ` (${project.config.browser.name})` : '';
    return Option.flatMap(baseName, (name) =>
        Option.firstSomeOf([Option.fromUndefinedOr(byProjectName.get(name)), Option.liftPredicate(name, (value) => browserSuffix !== '' && value.endsWith(browserSuffix)).pipe(Option.flatMap((value) => Option.fromUndefinedOr(byProjectName.get(value.slice(0, -browserSuffix.length)))))]),
    ).pipe(Option.getOrUndefined);
};

const run = Effect.gen(function* () {
    const { root, words, group } = yield* Effect.flatMap(Effect.tryPromise({ try: () => text(process.stdin), catch: (cause) => new Cause.UnknownError(cause, 'Failed to read batch input from stdin') }), Schema.decodeEffect(Run));
    const { config, attachmentsDir, benchmark = false } = Array.headNonEmpty(group).options;
    const entry = resolve(root, config);
    const require: (specifier: 'vitest/node') => {
        readonly createVitest: (options: CliOptions & { readonly benchmarkOnly?: boolean }) => Promise<Vitest>;
        readonly parseCLI: typeof parseCLI;
        readonly TestsNotFoundError: typeof TestsNotFoundError;
    } = createRequire(entry);
    const node = require('vitest/node');
    const mode = benchmark ? 'bench' : 'run';
    const { filter, options } = node.parseCLI(['vitest', mode, ...words]);
    const alone = group.length === 1;
    const vitest = yield* Effect.tryPromise({
        try: () =>
            node.createVitest({
                allowOnly: false,
                update: 'none',
                ...options,
                config: entry,
                watch: false,
                ...(benchmark && { benchmarkOnly: true, coverage: { enabled: false } }),
                project: group.flatMap((task) => selectProjects(task.options.projects, benchmark)),
                ...(alone && attachmentsDir !== undefined && { attachmentsDir: resolve(root, attachmentsDir) }),
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${config} does not start Vitest: ${errorReason(cause)}`),
    });
    const homes = new Map(group.map(({ id, project }) => [alone ? '.' : project.data.root, id]));
    const byProjectName = new Map(
        group.flatMap(({ id, options: { projects } }) =>
            selectProjects(projects, benchmark)
                .filter((name) => name !== '')
                .map((name) => [name, id] as const),
        ),
    );
    const owner = (at: string) => findProjectForPath(normalizePath(relative(root, at)), homes);
    const owners = new Map(vitest.projects.map((project) => [project.name, byProjectName.get(project.name) ?? (benchmark ? resolveBenchOwner(project, byProjectName) : undefined) ?? owner(project.config.root)] as const));
    vitest.projects.forEach((project) => {
        Option.match(Option.fromUndefinedOr(group.find(({ id }) => id === owners.get(project.name))?.options.attachmentsDir), {
            onNone: Function.constVoid,
            onSome: (folder) => {
                Object.assign(project.config, { attachmentsDir: resolve(root, folder) });
            },
        });
    });
    const runResult = yield* Effect.tryPromise({
        try: () => vitest.start(filter),
        catch: (cause) => new Cause.UnknownError(cause, `vitest ${mode} over ${config} stops before it reports: ${errorReason(cause)}`),
    }).pipe(
        Effect.catchIf(
            ({ cause }) => cause instanceof node.TestsNotFoundError,
            () => Effect.succeed<TestRunResult>({ testModules: [], unhandledErrors: [] }),
        ),
        Effect.ensuring(Effect.promise(() => vitest.close())),
    );
    const reports = [
        ...runResult.testModules.flatMap((mod) => moduleErrors(mod, owners.get(mod.project.name))),
        ...(vitest.config.dangerouslyIgnoreUnhandledErrors ? [] : runResult.unhandledErrors).map((error) => ({
            by: Predicate.hasProperty(error, 'VITEST_TEST_PATH') && Predicate.isString(error.VITEST_TEST_PATH) ? owner(error.VITEST_TEST_PATH) : null,
            said: `unhandled error: ${Formatter.format(error)}`,
        })),
    ];
    const exited = reports.length === 0 && Predicate.isTruthy(process.exitCode) ? [{ by: null, said: `vitest ${mode} over ${config} sets exit code ${process.exitCode} with no test failing, as a run-level check failed` }] : [];
    const kind = benchmark ? 'benchmark' : 'test';
    return group.map(({ id }) => {
        const own = runResult.testModules.filter((mod) => owners.get(mod.project.name) === id);
        const lines = [...(own.length > 0 || vitest.config.passWithNoTests ? [] : [`no ${kind} module of ${id} ran`]), ...[...reports, ...exited].filter(({ by }) => (by ?? id) === id).map(Struct.get('said'))];
        const times = own.flatMap(moduleTimes);
        return {
            task: id,
            result: {
                success: lines.length === 0 && own.every((mod) => mod.ok()),
                terminalOutput: lines.join('\n'),
                ...(Array.isReadonlyArrayNonEmpty(times) && {
                    startTime: Math.round(Array.min(times, Number.Order)),
                    endTime: Math.round(Array.max(times, Number.Order)),
                }),
            },
        };
    });
});

const writeOutcome = (outcome: string) =>
    Effect.callback<void, Cause.UnknownError>((resume) => {
        const stream = createWriteStream('', { fd: 3 });
        stream.once('finish', () => resume(Effect.void));
        stream.once('error', (cause) => resume(Effect.fail(new Cause.UnknownError(cause, 'Failed to write Vitest batch outcome to fd 3'))));
        stream.end(outcome);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const runVitest = executor.batch(Options, (tasks, { root, targetName }) => {
    const normalized = tasks.map((task) => {
        const target = task.id.slice(task.project.name.length + 1).split(':')[0] ?? targetName ?? '';
        const executorName = task.options.benchmark === undefined ? task.project.data.targets?.[target]?.executor : undefined;
        return executorName !== undefined && parseExecutor(executorName)[1] === 'bench' ? { ...task, options: { ...task.options, benchmark: true } } : task;
    });
    return Stream.fromIterable(Record.values(Array.groupBy(normalized, ({ options }) => hashObject(Struct.omit(options, ['projects', 'attachmentsDir']))))).pipe(
        Stream.mapEffect(
            Effect.fnUntraced(function* (group) {
                const { config, __unparsed__: words } = Array.headNonEmpty(group).options;
                const child = ChildProcess.make(process.execPath, [import.meta.filename], {
                    cwd: dirname(resolve(root, config)),
                    env: { ...env, NODE_ENV: env['NODE_ENV'] ?? 'test', TEST: 'true', VITEST: 'true' },
                    detached: false,
                    stdin: Schema.encodeEffect(Run)({ root, words, group }).pipe(Effect.orDie, Stream.fromEffect, Stream.encodeText),
                    stdout: 'inherit',
                    stderr: 'inherit',
                    additionalFds: { fd3: { type: 'output' } },
                });
                const outcome = Effect.map(child, (handle) => handle.getOutputFd(3)).pipe(Stream.unwrap, Stream.decodeText, Stream.mkString, Effect.flatMap(Schema.decodeEffect(Outcome)));
                const [startTime, exit, endTime] = yield* Effect.all([Clock.currentTimeMillis, outcome.pipe(Effect.flatten, Effect.exit), Clock.currentTimeMillis]);
                const results = Exit.isSuccess(exit) ? exit.value : group.map(({ id }) => ({ task: id, result: { success: false, terminalOutput: exit.cause.pipe(Cause.squash, Formatter.format) } }));
                return results.map(({ task, result }) => ({ task, result: { startTime, endTime, ...result } }));
            }, Effect.scoped),
            { concurrency: availableParallelism(), unordered: true },
        ),
        Stream.flattenIterable,
    );
});

const runMain = () => {
    run.pipe(Effect.exit, Effect.flatMap(Schema.encodeEffect(Outcome)), Effect.flatMap(writeOutcome), Effect.runFork);
};
(import.meta.main ? runMain : Function.constVoid)();

// --- [EXPORTS] -------------------------------------------------------------------------

export { runVitest };
