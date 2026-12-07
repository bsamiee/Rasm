import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { delimiter, dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { pathToFileURL } from 'node:url';
import { type ExecutorContext, type ProjectGraphProjectNode, readJsonFile, type TaskGraph } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { evaluate } from '@rasm/nx/worker';
import { run } from '@rasm/process/run';
import { Array, Cause, Clock, Effect, Number, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';

// --- [TYPES] ---------------------------------------------------------------------------

type BatchLintExecutor = (taskGraph: TaskGraph, inputs: Record.ReadonlyRecord<string, Record<string, unknown>>, overrides: Record<string, unknown>, context: ExecutorContext) => AsyncIterable<BatchExecutorTaskResult>;

interface CheckTask {
    readonly id: string;
    readonly options: CheckOptions & { readonly __unparsed__: readonly string[] };
    readonly project: ProjectGraphProjectNode;
}

interface SubcheckOutcome {
    readonly success: boolean;
    readonly output: string;
}

// --- [MODELS] --------------------------------------------------------------------------

const OxlintOptions = Schema.Struct({
    config: Schema.optionalKey(Schema.String),
    denyWarnings: Schema.optionalKey(Schema.Boolean),
    maxWarnings: Schema.optionalKey(Schema.Finite),
    nestedProjectRoots: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    lintFilePatterns: Schema.Array(Schema.String).pipe(Schema.optionalKey),
});

const TscOptions = Schema.Struct({
    commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray),
    cwd: Schema.optionalKey(Schema.String),
});

const KnipOptions = Schema.Struct({
    config: Schema.optionalKey(Schema.String),
    workspaces: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

class CheckOptions extends Schema.Opaque<CheckOptions>()(
    Schema.Struct({
        oxlint: OxlintOptions.pipe(Schema.optionalKey).annotate({ description: 'Oxlint options forwarded to @nx/oxlint in one batched process across all tasks' }),
        tsc: TscOptions.pipe(Schema.optionalKey).annotate({ description: 'TypeScript noEmit type-checking commands run for projects without a build target' }),
        publint: Schema.Boolean.annotate({ description: 'Lints the packed tarball against package.json with publint --strict', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        knip: KnipOptions.pipe(Schema.optionalKey).annotate({ description: 'Workspace-wide unused files, exports, and dependencies check via knip' }),
    }).annotate({
        description: 'Runs Oxlint in one batched process across all tasks, concurrently with TypeScript noEmit checks, publint tarball checks, and knip workspace checks',
    }),
) {}

const BatchResults = Schema.Array(
    Schema.Struct({
        task: Schema.String,
        result: Schema.Struct({
            success: Schema.Boolean,
            terminalOutput: Schema.String,
            startTime: Schema.Finite,
            endTime: Schema.Finite,
        }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const withLocalBins = (workspaceRoot: string, cwd: string): Record.ReadonlyRecord<string, string> => ({
    PATH: [join(cwd, 'node_modules', '.bin'), join(workspaceRoot, 'node_modules', '.bin'), env['PATH'] ?? env['Path'] ?? ''].filter(String.isNonEmpty).join(delimiter),
});

const resolveBatchLintUrl = Effect.fnUntraced(function* (workspaceRoot: string) {
    const require = createRequire(import.meta.url);
    const manifestPath = yield* Effect.try({
        try: () => require.resolve('@nx/oxlint/executors.json', { paths: [workspaceRoot, import.meta.dirname] }),
        catch: (cause) => new Cause.UnknownError(cause, '@nx/oxlint/executors.json could not be resolved'),
    });
    const entry = yield* Effect.try({
        try: () => readJsonFile<ExecutorsJson>(manifestPath).executors?.['lint'],
        catch: (cause) => new Cause.UnknownError(cause, `${manifestPath} could not be read`),
    });
    const batchPath = entry !== undefined && !Predicate.isString(entry) ? entry.batchImplementation : undefined;
    const target = yield* Effect.fromNullishOr(batchPath).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${manifestPath} declares no lint batchImplementation`)));
    return pathToFileURL(resolve(dirname(manifestPath), target.endsWith('.js') ? target : `${target}.js`)).href;
});

const runOxlintInWorker = (batchUrl: string, taskGraph: TaskGraph, inputs: Record.ReadonlyRecord<string, Record<string, unknown>>, root: string) =>
    evaluate.once(new URL(import.meta.resolve('#/executors/check/worker')), { batchUrl, taskGraph, inputs, root }, '@nx/oxlint worker execution failed').pipe(Effect.flatMap(Schema.decodeUnknownEffect(BatchResults)));

const runOxlintInProcess = Effect.fnUntraced(function* (batchUrl: string, taskGraph: TaskGraph, inputs: Record.ReadonlyRecord<string, Record<string, unknown>>, context: ExecutorContext) {
    const loaded = yield* Effect.tryPromise({
        try: (): Promise<{ readonly default?: BatchLintExecutor }> => import(batchUrl),
        catch: (cause) => new Cause.UnknownError(cause, `${batchUrl} could not be imported from @nx/oxlint`),
    });
    const batchLint = yield* Effect.fromNullishOr(loaded.default).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${batchUrl} exports no default batch lint executor`)));
    return yield* Effect.tryPromise({
        try: () => globalThis.Array.fromAsync(batchLint(taskGraph, inputs, {}, context)),
        catch: (cause) => new Cause.UnknownError(cause, '@nx/oxlint batch execution failed'),
    });
});

const runCaptured = (argv: Array.NonEmptyReadonlyArray<string>, cwd: string, workspaceRoot: string) =>
    run(argv, { cwd, env: withLocalBins(workspaceRoot, cwd) }).pipe(
        Effect.map(({ stdout, stderr }): SubcheckOutcome => ({ success: true, output: [stdout, stderr].filter(String.isNonEmpty).join('\n') })),
        Effect.catchTag('ExitError', ({ stdout, stderr }) => Effect.succeed<SubcheckOutcome>({ success: false, output: [stdout, stderr].filter(String.isNonEmpty).join('\n') })),
    );

const executeOxlintBatch = Effect.fnUntraced(function* (lintTasks: Array.NonEmptyReadonlyArray<CheckTask>, context: ExecutorContext, offThread: boolean) {
    const batchUrl = yield* resolveBatchLintUrl(context.root);
    const taskGraph: TaskGraph = {
        roots: lintTasks.map(Struct.get('id')),
        tasks: Record.fromEntries(lintTasks.map(({ id, project }) => [id, { id, target: { project: project.name, target: context.targetName ?? 'check' }, projectRoot: project.data.root, overrides: {}, outputs: [], parallelism: true, cache: true }])),
        dependencies: Record.fromEntries(lintTasks.map(({ id }) => [id, []])),
        continuousDependencies: Record.fromEntries(lintTasks.map(({ id }) => [id, []])),
    };
    const inputs = Record.fromEntries(lintTasks.map(({ id, options }) => [id, { ...options.oxlint, ...(options.__unparsed__.length > 0 && { __unparsed__: [...options.__unparsed__] }) }]));
    const results = yield* offThread ? runOxlintInWorker(batchUrl, taskGraph, inputs, context.root) : runOxlintInProcess(batchUrl, taskGraph, inputs, context);
    return new Map(results.map(({ task, result }) => [task, result] as const));
});

const runOxlintBatch = (tasks: readonly CheckTask[], context: ExecutorContext, offThread: boolean) =>
    Array.match(
        tasks.filter(({ options }) => options.oxlint !== undefined),
        {
            onEmpty: () => Effect.succeed(new Map<string, BatchExecutorTaskResult['result']>()),
            onNonEmpty: (lintTasks) => executeOxlintBatch(lintTasks, context, offThread),
        },
    );

const runTaskSubchecks = Effect.fnUntraced(function* ({ options, project }: CheckTask, workspaceRoot: string) {
    const projectDir = resolve(workspaceRoot, project.data.root);
    const startTime = yield* Clock.currentTimeMillis;
    const activeCount = globalThis.Number(options.oxlint !== undefined) + globalThis.Number(options.tsc !== undefined) + globalThis.Number(options.publint) + globalThis.Number(options.knip !== undefined);
    const passthrough = activeCount === 1 ? options.__unparsed__ : [];
    const checks = [
        ...(options.tsc === undefined
            ? []
            : [
                  Effect.forEach(options.tsc.commands, (command) => {
                      const cwd = resolve(workspaceRoot, options.tsc?.cwd ?? project.data.root);
                      return runCaptured(Array.appendAll(command, passthrough), cwd, workspaceRoot);
                  }),
              ]),
        ...(options.publint ? [Effect.map(runCaptured(Array.appendAll(['publint', '--strict'] as const, passthrough), projectDir, workspaceRoot), Array.of)] : []),
        ...(options.knip === undefined
            ? []
            : [Effect.map(runCaptured(Array.appendAll(['knip', ...(options.knip.config === undefined ? [] : ['--config', options.knip.config]), ...options.knip.workspaces.flatMap((workspace) => ['--workspace', workspace])] as const, passthrough), workspaceRoot, workspaceRoot), Array.of)]),
    ];
    const outcomes = (yield* Effect.all(checks, { concurrency: 'unbounded' })).flat();
    return { outcomes, startTime, endTime: yield* Clock.currentTimeMillis };
});

const combineResult = (id: string, lint: BatchExecutorTaskResult['result'] | undefined, sub: { readonly outcomes: readonly SubcheckOutcome[]; readonly startTime: number; readonly endTime: number } | undefined, fallbackNow: number): BatchExecutorTaskResult => {
    const outcomes = sub?.outcomes ?? [];
    const starts = [lint?.startTime, sub?.startTime].filter(Predicate.isNumber);
    const ends = [lint?.endTime, sub?.endTime].filter(Predicate.isNumber);
    return {
        task: id,
        result: {
            success: (lint?.success ?? true) && outcomes.every(Struct.get('success')),
            terminalOutput: [lint?.terminalOutput ?? '', ...outcomes.map(Struct.get('output'))].filter(String.isNonEmpty).join('\n'),
            startTime: Array.match(starts, { onEmpty: () => fallbackNow, onNonEmpty: Array.min(Number.Order) }),
            endTime: Array.match(ends, { onEmpty: () => fallbackNow, onNonEmpty: Array.max(Number.Order) }),
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const checkTypescript = executor.batch(CheckOptions, (tasks, context) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const hasSubchecks = tasks.some(({ options }) => options.tsc !== undefined || options.publint || options.knip !== undefined);
            const subcheckEntries = Effect.forEach(
                tasks,
                Effect.fnUntraced(function* (task) {
                    return [task.id, yield* runTaskSubchecks(task, context.root)] as const;
                }),
                { concurrency: availableParallelism() },
            );
            const [subchecks, lintResults] = yield* Effect.all([Effect.map(subcheckEntries, (entries) => new Map(entries)), runOxlintBatch(tasks, context, hasSubchecks)], { concurrency: 'unbounded' });
            const fallbackNow = yield* Clock.currentTimeMillis;
            return Stream.fromIterable(tasks.map(({ id }) => combineResult(id, lintResults.get(id), subchecks.get(id), fallbackNow)));
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { checkTypescript };
