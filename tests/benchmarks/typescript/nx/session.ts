import { rm } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import process, { execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { NxJsonConfiguration, TaskGraph } from '@nx/devkit';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { PerformanceAnalysis, type TaskTiming } from 'nx/src/tasks-runner/life-cycles/performance-analysis';
import { computeWallClockMs } from 'nx/src/utils/perf-report';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FALLBACK_NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const INHERITED = /^NODE_(?:DISABLE_)?COMPILE_CACHE$|^NX_(?:PERF_LOGGING$|PROFILE$|SELF_HOSTED_REMOTE_CACHE_)/v;
const PERF_REPORT_FILE = /^(?:\d+_(?:daemon|main|plugin-worker|task-worker)|nx-perf-.+)\.json$/v;
const PLUGIN_SPAN = /^Load Nx Plugin: |:create(?:Dependencies|Nodes)$|^(?:load|spawn|start)-plugin-worker:/v;
const PLUGIN_PATH_PREFIX = /^Load Nx Plugin: .*[\/\\]node_modules[\/\\](?:\.pnpm[\/\\][^\/\\]+[\/\\]node_modules[\/\\])?/v;
const ROLE_METRICS = { main: 'perf_wall_ns', 'plugin-worker': 'plugin_worker_wall_ns', daemon: 'daemon_wall_ns', 'task-worker': 'task_worker_wall_ns' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ServerProcess = Schema.fromJsonString(Schema.Struct({ processId: Schema.Int }));
const ProcessReport = Schema.fromJsonString(
    Schema.Struct({
        pid: Schema.optionalKey(Schema.Int),
        role: Schema.Literals(['main', 'daemon', 'plugin-worker', 'task-worker']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('main' as const))),
        command: Schema.String,
        wallClockMs: Schema.optionalKey(Schema.Finite),
        entries: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, durationMs: Schema.Finite, source: Schema.optionalKey(Schema.Literals(['js', 'native'])), startTime: Schema.optionalKey(Schema.Finite) })),
        gc: Schema.optionalKey(Schema.Struct({ totalMs: Schema.Finite })),
    }),
);
const TaskStatus = Schema.Literals(['success', 'failure', 'skipped', 'local-cache-kept-existing', 'local-cache', 'remote-cache', 'stopped']);
const TaskTrace = Schema.Struct({
    name: Schema.NonEmptyString,
    ph: Schema.String,
    ts: Schema.Finite,
    dur: Schema.optionalKey(Schema.Finite),
    tid: Schema.optionalKey(Schema.Int),
    args: Schema.optionalKey(Schema.Struct({ target: Schema.optionalKey(Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) })), status: Schema.optionalKey(TaskStatus) })),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const wallMsOf = (entries: readonly { readonly durationMs: number; readonly startTime?: number }[], fallback?: number): Option.Option<number> => {
    const timed = entries.flatMap(({ durationMs, startTime }) => (startTime === undefined ? [] : [{ startTime, duration: durationMs }]));
    return Option.liftPredicate(timed, Array.isReadonlyArrayNonEmpty).pipe(
        Option.map(computeWallClockMs),
        Option.orElse(() => Option.fromUndefinedOr(fallback)),
        Option.orElse(() => Option.liftPredicate(entries, Array.isReadonlyArrayNonEmpty).pipe(Option.map((all) => Number.sumAll(all.map(Struct.get('durationMs')))))),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const openNxSession = Effect.fnUntraced(function* (daemon: 'true' | 'false', { workspace, mode, profiles, nxJson }: { readonly workspace: string; readonly mode: 'default' | 'update' | 'profile' | 'smoke'; readonly profiles: string; readonly nxJson?: NxJsonConfiguration }) {
    const fs = yield* FileSystem.FileSystem;
    const nxBin = Result.try({ try: () => createRequire(join(workspace, 'package.json')).resolve('nx/bin/nx'), catch: () => FALLBACK_NX }).pipe(Result.getOrElse(() => FALLBACK_NX));
    const stopDaemon = [execPath, nxBin, 'reset', '--onlyDaemon'] as const;
    const removeDir = (dir: string) => Effect.tryPromise({ try: () => rm(dir, { recursive: true, force: true, maxRetries: 10 }), catch: NxError.from({ _tag: 'Unavailable' }, dir) }).pipe(Effect.orDie);
    const data = yield* Effect.acquireRelease(fs.makeTempDirectory({ prefix: 'nx-bench-' }), removeDir);
    const socket = yield* Effect.acquireRelease(fs.makeTempDirectory({ prefix: 'nxb-', ...(platform !== 'win32' && { directory: '/tmp' }) }), removeDir);
    const directories = NxWorkspace.isolatedDirectories(data);
    yield* fs.copy(NxWorkspace.dataDirectory(workspace, 'cpp'), join(directories.NX_WORKSPACE_DATA_DIRECTORY, 'cpp')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
    const variables = { ...Record.filter(process.env, (_, key) => !INHERITED.test(key)), NX_DAEMON: daemon, ...directories, NX_SOCKET_DIR: socket, NX_TUI: 'false', NX_NO_CLOUD: 'true', NODE_COMPILE_CACHE: join(data, 'compile'), FORCE_COLOR: '0' };
    yield* Effect.addFinalizer(() => run(stopDaemon, { cwd: workspace, env: { ...Struct.omit(variables, ['NODE_COMPILE_CACHE']), NODE_DISABLE_COMPILE_CACHE: '1' }, extendEnv: false }).pipe(Effect.orDie));
    return {
        stopDaemon,
        dataDirectory: variables.NX_WORKSPACE_DATA_DIRECTORY,
        cacheDirectory: variables.NX_CACHE_DIRECTORY,
        run: (args: readonly string[], added: Record.ReadonlyRecord<string, string> = {}) => run([execPath, nxBin, ...args], { cwd: workspace, env: { ...variables, ...added }, extendEnv: false }),
        measure: Effect.fnUntraced(function* ({
            name,
            args,
            runs = 10,
            prepare,
            variables: added = {},
            profileTasks = false,
        }: {
            readonly name: string;
            readonly args: readonly string[];
            readonly runs?: number;
            readonly prepare?: readonly string[];
            readonly variables?: Record.ReadonlyRecord<string, string>;
            readonly profileTasks?: boolean;
        }) {
            const directory = join(mode === 'profile' ? profiles : join(data, 'reports'), name.replaceAll(/[^\w\-.]+/gv, '-'));
            const output = join(directory, 'output.txt');
            const tasksProfile = join(directory, 'tasks.json');
            yield* fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })));
            const prepared = yield* Option.fromUndefinedOr(prepare).pipe(
                Option.map((words) => Effect.fromResult(CommandLine.join(words))),
                Effect.transposeOption,
            );
            const processed = yield* Hyperfine.measure([execPath, nxBin, ...args], {
                name,
                runs: mode === 'smoke' || mode === 'profile' ? 1 : runs,
                output,
                prepare: Option.getOrUndefined(prepared),
                cwd: workspace,
                env: { ...variables, ...added, NX_PERF_LOGGING: directory, ...((mode === 'profile' || profileTasks) && { NX_PROFILE: tasksProfile }), ...(mode === 'profile' && { NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--cpu-prof', `--cpu-prof-dir=${directory}`].join(' ') }) },
            });
            const server = yield* NxWorkspace.read(join(variables.NX_WORKSPACE_DATA_DIRECTORY, 'd/server-process.json')).pipe(Effect.flatMap((text) => text.pipe(Option.map(Schema.decodeEffect(ServerProcess)), Effect.transposeOption)));
            const resident = yield* server.pipe(
                Option.map(({ processId }) =>
                    run(['ps', '-o', 'rss=', '-p', `${processId}`], { cwd: workspace }).pipe(
                        Effect.flatMap(({ stdout }) =>
                            Option.filter(Number.parse(stdout.trim()), (kib) => kib > 0).pipe(
                                Option.map((kib) => kib * 1024),
                                Effect.fromOption,
                            ),
                        ),
                        Effect.mapError(NxError.from({ _tag: 'Missing', expected: `resident bytes of daemon ${processId}` }, name)),
                    ),
                ),
                Effect.transposeOption,
            );
            const files = yield* NxWorkspace.list(directory);
            const reports = yield* Effect.forEach(
                files.filter((file) => PERF_REPORT_FILE.test(file)),
                (file) => Effect.flatMap(fs.readFileString(join(directory, file)), Schema.decodeEffect(ProcessReport)),
            ).pipe(Effect.map(Array.filter((report) => report.role !== 'main' || report.command === args.join(' '))));
            const analysis = yield* NxWorkspace.read(tasksProfile).pipe(
                Effect.flatMap((text) => text.pipe(Option.map(Schema.decodeEffect(TaskTrace)), Effect.transposeOption)),
                Effect.map(
                    Option.flatMap((events) => {
                        const completed = events.filter((event) => event.ph === 'X' && event.dur !== undefined);
                        const byGroup = Array.groupBy(completed, ({ tid }) => `${tid ?? 0}`);
                        const timings = new Map<string, TaskTiming>(completed.map(({ name: id, ts, dur = 0 }) => [id, { startTime: ts / 1e3, endTime: (ts + dur) / 1e3, continuous: false }]));
                        const statuses = new Map<string, typeof TaskStatus.Type>(completed.flatMap(({ name: id, args: eventArgs }) => (eventArgs?.status === undefined ? [] : [[id, eventArgs.status] as const])));
                        const batchSiblings = new Map<string, string[]>(completed.map(({ name: id, tid }) => [id, (byGroup[`${tid ?? 0}`] ?? []).flatMap((sibling) => (sibling.name === id ? [] : [sibling.name]))]));
                        const taskGraph: TaskGraph = {
                            roots: completed.map(Struct.get('name')),
                            tasks: Record.fromIterableWith(completed, ({ name: id, args: eventArgs }) => [id, { id, target: eventArgs?.target ?? { project: id.split(':')[0] ?? id, target: id.split(':')[1] ?? 'run' }, overrides: {}, outputs: [], cache: true }]),
                            dependencies: Record.fromIterableWith(completed, ({ name: id }) => [id, []]),
                            continuousDependencies: Record.fromIterableWith(completed, ({ name: id }) => [id, []]),
                        };
                        return Option.fromNullishOr(new PerformanceAnalysis(timings, statuses, taskGraph, batchSiblings, availableParallelism(), { ...(nxJson !== undefined && { nxJson }) }).summary());
                    }),
                ),
            );
            const spans = Array.groupBy(
                reports.flatMap(({ entries }) =>
                    Record.toEntries(
                        Array.groupBy(
                            entries.filter((entry) => PLUGIN_SPAN.test(entry.name)),
                            ({ name: span }) => span.replace(PLUGIN_PATH_PREFIX, 'Load Nx Plugin: '),
                        ),
                    ).flatMap(([span, group]) => Option.toArray(wallMsOf(group)).map((ms) => ({ span, ms }))),
                ),
                Struct.get('span'),
            );
            const summary = Option.toArray(analysis);
            const milliseconds = {
                ...Record.mapEntries(ROLE_METRICS, (metric, role) => [metric, reports.filter((report) => report.role === role).flatMap(({ entries, wallClockMs }) => Option.toArray(wallMsOf(entries, wallClockMs)))]),
                gc_ns: reports.flatMap(({ gc }) => Array.fromNullishOr(gc?.totalMs)),
                pre_dispatch_hash_ns: reports.flatMap(({ entries }) => Option.toArray(wallMsOf(entries.filter((entry) => entry.name.startsWith('hash'))))),
                critical_path_ns: summary.map(Struct.get('criticalPathDuration')),
                coordinator_overhead_ns: summary.map(Struct.get('coordinatorOverhead')),
                slot_contended_ns: summary.map(({ recoverableByParallel, recoverableByMachines }) => recoverableByParallel + recoverableByMachines),
                ...Record.map(spans, Array.map(Struct.get('ms'))),
            };
            const failures = processed.flatMap(({ error }) => Array.fromNullishOr(error));
            const benchmark = {
                name,
                metrics: {
                    ...Record.fromEntries(processed.flatMap(({ metrics }) => Record.toEntries(metrics))),
                    ...Record.getSomes(Record.map(milliseconds, (samples) => Option.map(Option.liftPredicate(samples, Array.isReadonlyArrayNonEmpty<number>), (held) => ({ unit: 'ns', budget: 'latency' as const, samples: Array.map(held, (ms) => ms * 1e6) })))),
                    ...Option.match(resident, { onNone: () => ({}), onSome: (bytes) => ({ daemon_resident_bytes: { unit: 'bytes', budget: 'ceiling' as const, samples: Array.of(bytes) } }) }),
                },
                ...(failures.length > 0 && { error: failures.join('; ') }),
            };
            return { benchmark, reports, analysis, server: Option.map(server, Struct.get('processId')), output: yield* fs.readFileString(output) };
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openNxSession };
