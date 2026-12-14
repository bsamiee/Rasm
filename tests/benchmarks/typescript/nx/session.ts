import { constants, existsSync } from 'node:fs';
import { copyFile, lstat, readlink, rm, symlink } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { availableParallelism } from 'node:os';
import { dirname, join } from 'node:path';
import { env, execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { NxJsonConfiguration, TaskGraph } from '@nx/devkit';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import type { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Number, Option, Record, Result, Schema, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { PerformanceAnalysis, type TaskTiming } from 'nx/src/tasks-runner/life-cycles/performance-analysis';
import { computeWallClockMs } from 'nx/src/utils/perf-report';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FALLBACK_NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const INHERITED = /^NX_(?:SELF_HOSTED_REMOTE_CACHE_|PERF_LOGGING$|PROFILE$)|^NODE_(?:DISABLE_)?COMPILE_CACHE$/u;
const PERF_REPORT_FILE = /^(?:\d+_(?:main|daemon|plugin-worker|task-worker)|nx-perf-.+)\.json$/u;
const PLUGIN_SPAN = /^Load Nx Plugin: |:create(?:Nodes|Dependencies)$|^(?:load|start|spawn)-plugin-worker:/u;
const PLUGIN_PATH_PREFIX = /^Load Nx Plugin: .*[\\/]node_modules[\\/](?:\.pnpm[\\/][^\\/]+[\\/]node_modules[\\/])?/u;
const ROLE_METRICS = {
    main: 'perf_wall_ns',
    'plugin-worker': 'plugin_worker_wall_ns',
    daemon: 'daemon_wall_ns',
    'task-worker': 'task_worker_wall_ns',
} as const;
const METRICS = ['time_wall_clock', 'time_cpu', 'memory_peak_resident', 'instructions'];
const CLONE_EXCLUDES = ['!**/{.git,.artifacts,.build,.cache,.nx,.venv,.swiftpm,.vscode,node_modules,target,dist,bin,obj}/**'] as const;
const GIT_IDENTITY = {
    GIT_AUTHOR_NAME: 'rasm-bench',
    GIT_AUTHOR_EMAIL: 'bench@rasm.local',
    GIT_COMMITTER_NAME: 'rasm-bench',
    GIT_COMMITTER_EMAIL: 'bench@rasm.local',
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const ServerProcess = Schema.fromJsonString(Schema.Struct({ processId: Schema.Int }));
const ProcessReport = Schema.fromJsonString(
    Schema.Struct({
        pid: Schema.optionalKey(Schema.Int),
        role: Schema.Literals(['main', 'daemon', 'plugin-worker', 'task-worker']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('main' as const))),
        command: Schema.String,
        wallClockMs: Schema.optionalKey(Schema.Finite),
        entries: Schema.Array(
            Schema.Struct({
                name: Schema.NonEmptyString,
                durationMs: Schema.Finite,
                source: Schema.optionalKey(Schema.Literals(['js', 'native'])),
                startTime: Schema.optionalKey(Schema.Finite),
            }),
        ),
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
    args: Schema.optionalKey(
        Schema.Struct({
            target: Schema.optionalKey(Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) })),
            status: Schema.optionalKey(TaskStatus),
        }),
    ),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveNx = (workspace: string): string => Result.try({ try: () => createRequire(join(workspace, 'package.json')).resolve('nx/bin/nx'), catch: () => FALLBACK_NX }).pipe(Result.getOrElse(() => FALLBACK_NX));

const wallMsOf = (entries: readonly { readonly durationMs: number; readonly startTime?: number }[], fallback?: number): Option.Option<number> => {
    const timed = entries.flatMap(({ durationMs, startTime }) => (startTime === undefined ? [] : [{ startTime, duration: durationMs }]));
    return Option.liftPredicate(timed, Array.isReadonlyArrayNonEmpty).pipe(
        Option.map(computeWallClockMs),
        Option.orElse(() => Option.fromUndefinedOr(fallback)),
        Option.orElse(() => Option.liftPredicate(entries, Array.isReadonlyArrayNonEmpty).pipe(Option.map((all) => Number.sumAll(all.map(Struct.get('durationMs')))))),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const NxSession = {
    stopDaemon: (workspace: string) => [execPath, resolveNx(workspace), 'reset', '--onlyDaemon'] as const,

    clone: Effect.fnUntraced(function* (workspace: string, { initGit = true }: { readonly initGit?: boolean } = {}) {
        const fs = yield* FileSystem.FileSystem;
        const destination = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-clone-' }).pipe(Effect.flatMap((at) => fs.realPath(at)));
        const hasGit = existsSync(join(workspace, '.git'));
        const files = yield* hasGit
            ? Effect.all({
                  deleted: run(['git', 'ls-files', '-z', '--deleted'], { cwd: workspace }).pipe(Effect.map(({ stdout }) => new Set(stdout.split('\0').filter(String.isNonEmpty)))),
                  tracked: run(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'], { cwd: workspace }).pipe(Effect.map(({ stdout }) => stdout.split('\0').filter(String.isNonEmpty))),
              }).pipe(Effect.map(({ deleted, tracked }) => tracked.filter((file) => !deleted.has(file))))
            : fs.glob(['**/*', ...CLONE_EXCLUDES], { root: workspace });
        const directories = Array.dedupe(['.', ...files.map(dirname)]);
        yield* Effect.forEach(directories, (dir) => fs.makeDirectory(join(destination, dir), { recursive: true }), { concurrency: 32, discard: true });
        yield* Effect.forEach(
            files,
            (file) => {
                const source = join(workspace, file);
                const target = join(destination, file);
                return Effect.tryPromise({
                    try: async () => {
                        const stat = await lstat(source);
                        await Match.value({ isSymlink: stat.isSymbolicLink(), isFile: stat.isFile() }).pipe(
                            Match.when({ isSymlink: true }, async () => symlink(await readlink(source), target)),
                            Match.when({ isFile: true }, () => copyFile(source, target, constants.COPYFILE_FICLONE).catch(() => copyFile(source, target))),
                            Match.orElse(() => Promise.resolve()),
                        );
                    },
                    catch: NxError.from({ _tag: 'Unavailable' }, source),
                });
            },
            { concurrency: 32, discard: true },
        );
        yield* Effect.forEach(
            [...directories.map((dir) => join(dir, 'node_modules')), '.venv'],
            (entry) => {
                const source = join(workspace, entry);
                return existsSync(source) ? fs.symlink(source, join(destination, entry)) : Effect.void;
            },
            { concurrency: 16, discard: true },
        );
        yield* initGit
            ? Effect.forEach(
                  [
                      ['git', 'init', '-q'],
                      ['git', 'add', '-A'],
                      ['git', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'bench-base'],
                  ] as const,
                  (argv) => run(argv, { cwd: destination, env: { ...env, ...GIT_IDENTITY }, extendEnv: false }),
                  { discard: true },
              )
            : Effect.void;
        return destination;
    }),

    open: Effect.fnUntraced(function* (daemon: 'true' | 'false', { workspace, mode, profiles, nxJson }: { readonly workspace: string; readonly mode: 'default' | 'update' | 'profile' | 'smoke'; readonly profiles: string; readonly nxJson?: NxJsonConfiguration }) {
        const fs = yield* FileSystem.FileSystem;
        const nxBin = resolveNx(workspace);
        const stopDaemon = [execPath, nxBin, 'reset', '--onlyDaemon'] as const;
        const removeDir = (dir: string) => Effect.tryPromise({ try: () => rm(dir, { recursive: true, force: true, maxRetries: 10 }), catch: NxError.from({ _tag: 'Unavailable' }, dir) }).pipe(Effect.ignore);
        const data = yield* Effect.acquireRelease(fs.makeTempDirectory({ prefix: 'nx-bench-' }), removeDir);
        const socket = yield* Effect.acquireRelease(fs.makeTempDirectory({ prefix: 'nxb-', ...(platform !== 'win32' && { directory: '/tmp' }) }), removeDir);
        const directories = NxWorkspace.isolatedDirectories(data);
        yield* fs.copy(NxWorkspace.dataDirectory(workspace, 'cpp'), join(directories.NX_WORKSPACE_DATA_DIRECTORY, 'cpp')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
        const variables = {
            ...Record.filter(env, (_, key) => !INHERITED.test(key)),
            NX_DAEMON: daemon,
            ...directories,
            NX_SOCKET_DIR: socket,
            NX_TUI: 'false',
            NX_NO_CLOUD: 'true',
            NODE_COMPILE_CACHE: join(data, 'compile'),
            FORCE_COLOR: '0',
        };
        yield* Effect.addFinalizer(() => run(stopDaemon, { cwd: workspace, env: { ...Struct.omit(variables, ['NODE_COMPILE_CACHE']), NODE_DISABLE_COMPILE_CACHE: '1' }, extendEnv: false }).pipe(Effect.orDie));
        return {
            nxBin,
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
                const directory = join(mode === 'profile' ? profiles : join(data, 'reports'), name.replaceAll(/[^\w.-]+/gu, '-'));
                const output = join(directory, 'output.txt');
                const tasksProfile = join(directory, 'tasks.json');
                yield* fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })));
                const command = yield* Effect.fromResult(CommandLine.join([execPath, nxBin, ...args]));
                const prepared = yield* Effect.forEach(Array.fromNullishOr(prepare), (words) => Effect.fromResult(CommandLine.join(words)));
                const { stdout } = yield* run(['hyperfine', '--shell=none', '--style=none', `--runs=${mode === 'smoke' || mode === 'profile' ? 1 : runs}`, `--metrics=${METRICS.join(',')}`, `--output=${output}`, '--export-json=-', ...prepared.map((words) => `--prepare=${words}`), command], {
                    cwd: workspace,
                    env: {
                        ...variables,
                        ...added,
                        NX_PERF_LOGGING: directory,
                        ...((mode === 'profile' || profileTasks) && { NX_PROFILE: tasksProfile }),
                        ...(mode === 'profile' && { NODE_OPTIONS: [...Array.fromNullishOr(env['NODE_OPTIONS']), '--cpu-prof', `--cpu-prof-dir=${directory}`].join(' ') }),
                    },
                    extendEnv: false,
                });
                const processed = yield* Hyperfine.entries(stdout, name);
                const server = yield* NxWorkspace.read(join(variables.NX_WORKSPACE_DATA_DIRECTORY, 'd/server-process.json')).pipe(Effect.flatMap((text) => text.pipe(Option.map(Schema.decodeEffect(ServerProcess)), Effect.transposeOption)));
                const resident = yield* server.pipe(
                    Option.map(({ processId }) =>
                        run(['ps', '-o', 'rss=', '-p', `${processId}`], { cwd: workspace }).pipe(
                            Effect.flatMap(({ stdout: rss }) => Option.filter(Number.parse(rss.trim()), (kib) => kib > 0).pipe(Option.map((kib) => kib * 1024), Effect.fromOption)),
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
                                tasks: Record.fromIterableWith(completed, ({ name: id, args: eventArgs }) => [
                                    id,
                                    {
                                        id,
                                        target: eventArgs?.target ?? { project: id.split(':')[0] ?? id, target: id.split(':')[1] ?? 'run' },
                                        overrides: {},
                                        outputs: [],
                                        cache: true,
                                    },
                                ]),
                                dependencies: Record.fromIterableWith(completed, ({ name: id }) => [id, []]),
                                continuousDependencies: Record.fromIterableWith(completed, ({ name: id }) => [id, []]),
                            };
                            return Option.fromNullishOr(new PerformanceAnalysis(timings, statuses, taskGraph, batchSiblings, availableParallelism(), { ...(nxJson !== undefined && { nxJson }) }).summary());
                        }),
                    ),
                );
                const roleSeries = Record.fromEntries(
                    Record.toEntries(ROLE_METRICS).map(([role, metric]) => [
                        metric,
                        {
                            unit: 'ns',
                            budget: 'latency' as const,
                            samples: reports.filter((report) => report.role === role).flatMap(({ entries, wallClockMs }) => Option.toArray(wallMsOf(entries, wallClockMs)).map((ms) => ms * 1e6)),
                        },
                    ]),
                );
                const pluginSamples = Array.groupBy(
                    reports.flatMap(({ entries }) =>
                        Record.toEntries(
                            Array.groupBy(
                                entries.filter((entry) => PLUGIN_SPAN.test(entry.name)),
                                ({ name: span }) => span.replace(PLUGIN_PATH_PREFIX, 'Load Nx Plugin: '),
                            ),
                        ).flatMap(([span, group]) => Option.toArray(wallMsOf(group)).map((ms) => ({ span, ns: ms * 1e6 }))),
                    ),
                    Struct.get('span'),
                );
                const hashSamples = reports.flatMap(({ entries }) => Option.toArray(wallMsOf(entries.filter((entry) => entry.name.startsWith('hash')))).map((ms) => ms * 1e6));
                const series: Record.ReadonlyRecord<string, Omit<(typeof Suite.Encoded)['benchmarks'][number]['metrics'][string], 'samples'> & { readonly samples: readonly number[] }> = {
                    ...Record.fromEntries(processed.flatMap(({ metrics }) => Record.toEntries(metrics))),
                    ...roleSeries,
                    gc_ns: { unit: 'ns', budget: 'latency', samples: reports.flatMap(({ gc }) => Array.fromNullishOr(gc?.totalMs).map((ms) => ms * 1e6)) },
                    pre_dispatch_hash_ns: { unit: 'ns', budget: 'latency', samples: hashSamples },
                    critical_path_ns: {
                        unit: 'ns',
                        budget: 'latency',
                        samples: analysis.pipe(
                            Option.map(({ criticalPathDuration }) => criticalPathDuration * 1e6),
                            Option.toArray,
                        ),
                    },
                    coordinator_overhead_ns: {
                        unit: 'ns',
                        budget: 'latency',
                        samples: analysis.pipe(
                            Option.map(({ coordinatorOverhead }) => coordinatorOverhead * 1e6),
                            Option.toArray,
                        ),
                    },
                    slot_contended_ns: {
                        unit: 'ns',
                        budget: 'latency',
                        samples: analysis.pipe(
                            Option.map(({ recoverableByParallel, recoverableByMachines }) => (recoverableByParallel + recoverableByMachines) * 1e6),
                            Option.toArray,
                        ),
                    },
                    daemon_resident_bytes: { unit: 'bytes', budget: 'ceiling', samples: Option.toArray(resident) },
                    ...Record.map(pluginSamples, (spans) => ({ unit: 'ns', budget: 'latency' as const, samples: spans.map(Struct.get('ns')) })),
                };
                const failures = processed.flatMap(({ error }) => Array.fromNullishOr(error));
                const benchmark: (typeof Suite.Encoded)['benchmarks'][number] = {
                    name,
                    metrics: Record.getSomes(Record.map(series, ({ samples, ...meta }) => Option.map(Option.liftPredicate(samples, Array.isReadonlyArrayNonEmpty<number>), (held) => ({ ...meta, samples: held })))),
                    ...(failures.length > 0 && { error: failures.join('; ') }),
                };
                return { benchmark, reports, analysis, server: Option.map(server, Struct.get('processId')), output: yield* fs.readFileString(output) };
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxSession };
