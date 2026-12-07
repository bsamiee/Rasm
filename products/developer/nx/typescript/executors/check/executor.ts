import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { delimiter, dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { detectPackageManager, type ExecutorContext, type ProjectGraphProjectNode, readJsonFile, type TaskGraph } from '@nx/devkit';
import type { BatchExecutorTaskResult } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Clock, Effect, FileSystem, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { packCommand } from '#/pack';

// --- [TYPES] ---------------------------------------------------------------------------

type BatchLintExecutor = (taskGraph: TaskGraph, inputs: Readonly<Record<string, Record<string, unknown>>>, overrides: Record<string, unknown>, context: ExecutorContext) => AsyncIterable<BatchExecutorTaskResult>;

interface CheckTask {
    readonly id: string;
    readonly options: typeof CheckOptions.Type & { readonly __unparsed__: readonly string[] };
    readonly project: ProjectGraphProjectNode;
}

interface SubcheckOutcome {
    readonly success: boolean;
    readonly output: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const OXLINT_WORKER_SOURCE = `
import { parentPort, workerData } from 'node:worker_threads';
const { batchUrl, taskGraph, inputs, root } = workerData;
const { default: batchLint } = await import(batchUrl);
if (typeof batchLint !== 'function') {
    throw new Error(\`\${batchUrl} exports no default batch lint executor\`);
}
const results = await Array.fromAsync(batchLint(taskGraph, inputs, {}, { root }));
parentPort?.postMessage(results);
`;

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

class AttwOptions extends Schema.Opaque<AttwOptions>()(
    Schema.Struct({
        profile: Schema.optionalKey(Schema.Literals(['strict', 'node16', 'esm-only'])),
    }),
) {}

const KnipOptions = Schema.Struct({
    config: Schema.optionalKey(Schema.String),
    workspaces: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

const CheckOptions = Schema.Struct({
    oxlint: OxlintOptions.pipe(Schema.optionalKey).annotate({ description: 'Oxlint options forwarded to @nx/oxlint in one batched process across all tasks' }),
    tsc: TscOptions.pipe(Schema.optionalKey).annotate({ description: 'TypeScript noEmit type-checking commands run for projects without a build target' }),
    publint: Schema.Boolean.annotate({ description: 'Lints the packed tarball against package.json with publint --strict', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    attw: AttwOptions.pipe(Schema.optionalKey).annotate({ description: 'Checks the packed tarball TypeScript declaration resolution with @arethetypeswrong/cli' }),
    knip: KnipOptions.pipe(Schema.optionalKey).annotate({ description: 'Workspace-wide unused files, exports, and dependencies check via knip' }),
}).annotate({
    description: 'Runs Oxlint in one batched process across all tasks, concurrently with TypeScript noEmit checks, publint and attw tarball checks, and knip workspace checks',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const withLocalBins = (workspaceRoot: string, cwd: string): Readonly<Record<string, string>> => ({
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

const runOxlintInWorker = Effect.fnUntraced(function* (batchUrl: string, taskGraph: TaskGraph, inputs: Readonly<Record<string, Record<string, unknown>>>, root: string) {
    const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(OXLINT_WORKER_SOURCE, { eval: true, workerData: { batchUrl, taskGraph, inputs, root } })));
    return yield* Effect.callback<readonly BatchExecutorTaskResult[], Cause.UnknownError>((resume) => {
        const settle = (outcome: Effect.Effect<readonly BatchExecutorTaskResult[], Cause.UnknownError>) => {
            worker.removeAllListeners();
            resume(outcome);
        };
        worker.once('message', (results: readonly BatchExecutorTaskResult[]) => settle(Effect.succeed(results)));
        worker.once('error', (cause: Error) => new Cause.UnknownError(cause, '@nx/oxlint worker execution failed').pipe(Effect.fail, settle));
        worker.once('exit', (code: number) => new Cause.UnknownError(code, `@nx/oxlint worker exited with code ${code}`).pipe(Effect.fail, settle));
        return Effect.sync(() => {
            worker.removeAllListeners();
        });
    });
}, Effect.scoped);

const runCaptured = (argv: Array.NonEmptyReadonlyArray<string>, cwd: string, workspaceRoot: string) =>
    run(argv, { cwd, env: withLocalBins(workspaceRoot, cwd) }).pipe(
        Effect.map(({ stdout, stderr }): SubcheckOutcome => ({ success: true, output: [stdout, stderr].filter(String.isNonEmpty).join('\n') })),
        Effect.catchTag('ExitError', ({ stdout, stderr }) => Effect.succeed<SubcheckOutcome>({ success: false, output: [stdout, stderr].filter(String.isNonEmpty).join('\n') })),
    );

const runOxlintBatch = Effect.fnUntraced(function* (tasks: readonly CheckTask[], context: ExecutorContext, offThread: boolean) {
    const lintTasks = tasks.filter(({ options }) => options.oxlint !== undefined);
    if (lintTasks.length === 0) {
        return new Map<string, BatchExecutorTaskResult['result']>();
    }
    const batchUrl = yield* resolveBatchLintUrl(context.root);
    const taskGraph: TaskGraph = {
        roots: lintTasks.map(Struct.get('id')),
        tasks: Record.fromEntries(lintTasks.map(({ id, project }) => [id, { id, target: { project: project.name, target: context.targetName ?? 'check' }, projectRoot: project.data.root, overrides: {}, outputs: [], parallelism: true, cache: true }])),
        dependencies: Record.fromEntries(lintTasks.map(({ id }) => [id, []])),
        continuousDependencies: Record.fromEntries(lintTasks.map(({ id }) => [id, []])),
    };
    const inputs = Record.fromEntries(lintTasks.map(({ id, options }) => [id, { ...options.oxlint, ...(options.__unparsed__.length > 0 && { __unparsed__: [...options.__unparsed__] }) }]));
    if (offThread) {
        return new Map((yield* runOxlintInWorker(batchUrl, taskGraph, inputs, context.root)).map(({ task, result }) => [task, result] as const));
    }
    const loaded = yield* Effect.tryPromise({
        try: (): Promise<{ readonly default?: BatchLintExecutor }> => import(batchUrl),
        catch: (cause) => new Cause.UnknownError(cause, `${batchUrl} could not be imported from @nx/oxlint`),
    });
    const batchLint = yield* Effect.fromNullishOr(loaded.default).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${batchUrl} exports no default batch lint executor`)));
    const results = yield* Effect.tryPromise({
        try: () => globalThis.Array.fromAsync(batchLint(taskGraph, inputs, {}, context)),
        catch: (cause) => new Cause.UnknownError(cause, '@nx/oxlint batch execution failed'),
    });
    return new Map(results.map(({ task, result }) => [task, result] as const));
});

const runTarballChecks = Effect.fnUntraced(function* (projectDir: string, workspaceRoot: string, hasPublint: boolean, attw: AttwOptions | undefined, passthrough: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const tempDir = yield* fs.makeTempDirectoryScoped();
    const packed = yield* runCaptured(packCommand(detectPackageManager(workspaceRoot), tempDir), projectDir, workspaceRoot);
    if (!packed.success) {
        return [packed] as const;
    }
    const [tarball] = yield* fs.glob(['*.tgz'], { root: tempDir });
    if (tarball === undefined) {
        return [{ success: false, output: `${projectDir}: package manager wrote no tarball` } satisfies SubcheckOutcome] as const;
    }
    const archive = join(tempDir, tarball);
    const checks = [
        ...(hasPublint ? [runCaptured(Array.appendAll(['publint', 'run', archive, '--strict'] as const, passthrough), projectDir, workspaceRoot)] : []),
        ...(attw === undefined ? [] : [runCaptured(Array.appendAll(['attw', archive, ...(attw.profile === undefined ? [] : ['--profile', attw.profile])] as const, passthrough), projectDir, workspaceRoot)]),
    ];
    return yield* Effect.all(checks, { concurrency: 'unbounded' });
}, Effect.scoped);

const runTaskSubchecks = Effect.fnUntraced(function* ({ options, project }: CheckTask, workspaceRoot: string) {
    const projectDir = resolve(workspaceRoot, project.data.root);
    const startTime = yield* Clock.currentTimeMillis;
    const activeCount = Number(options.oxlint !== undefined) + Number(options.tsc !== undefined) + Number(options.publint) + Number(options.attw !== undefined) + Number(options.knip !== undefined);
    const passthrough = activeCount === 1 ? options.__unparsed__ : [];
    const checks: readonly Effect.Effect<readonly SubcheckOutcome[], Cause.UnknownError | Error, Effect.Services<ReturnType<typeof runCaptured>> | FileSystem.FileSystem>[] = [
        ...(options.tsc === undefined
            ? []
            : [
                  Effect.forEach(options.tsc.commands, (command) => {
                      const cwd = resolve(workspaceRoot, options.tsc?.cwd ?? project.data.root);
                      return runCaptured(Array.appendAll(command, passthrough), cwd, workspaceRoot);
                  }),
              ]),
        ...(options.publint || options.attw !== undefined ? [runTarballChecks(projectDir, workspaceRoot, options.publint, options.attw, passthrough)] : []),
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
            startTime: starts.length > 0 ? Math.min(...starts) : fallbackNow,
            endTime: ends.length > 0 ? Math.max(...ends) : fallbackNow,
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor.batch(CheckOptions, (tasks, context) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const hasSubchecks = tasks.some(({ options }) => options.tsc !== undefined || options.publint || options.attw !== undefined || options.knip !== undefined);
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

export { execute };
