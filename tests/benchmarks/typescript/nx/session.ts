import { join } from 'node:path';
import { env, execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Record, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { ProcessMetricsCollector } from 'nx/src/native';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const STOP_DAEMON = [execPath, NX, 'reset', '--onlyDaemon'] as const;
const INHERITED = /^NX_(?:SELF_HOSTED_REMOTE_CACHE_|PERF_LOGGING$|PROFILE$)|^NODE_(?:DISABLE_)?COMPILE_CACHE$/u;
const PLUGIN_SPAN = /^Load Nx Plugin: |:create(?:Nodes|Dependencies)$/u;
const METRICS = {
    time_wall_clock: { unit: 's', budget: 'latency' },
    time_cpu: { unit: 's', budget: 'latency' },
    memory_peak_resident: { unit: 'bytes', budget: 'ceiling' },
    instructions: { unit: 'count', budget: 'instructions' },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Measurements = Schema.fromJsonString(Schema.Struct({ results: Schema.Tuple([Schema.Struct({ measurements: Schema.NonEmptyArray(Schema.Struct(Record.map(METRICS, () => Schema.optionalKey(Schema.Struct({ value: Schema.Finite }))))) })]) }));
const ServerProcess = Schema.fromJsonString(Schema.Struct({ processId: Schema.Int }));
const ProcessReport = Schema.fromJsonString(
    Schema.Struct({
        command: Schema.String,
        entries: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, durationMs: Schema.Finite })),
        gc: Schema.optionalKey(Schema.Struct({ totalMs: Schema.Finite })),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const NxSession = {
    stopDaemon: STOP_DAEMON,
    open: Effect.fnUntraced(function* (daemon: 'true' | 'false', { workspace, mode, profiles }: { readonly workspace: string; readonly mode: 'default' | 'update' | 'profile' | 'smoke'; readonly profiles: string }) {
        const fs = yield* FileSystem.FileSystem;
        const data = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-' });
        const socket = yield* fs.makeTempDirectoryScoped({ prefix: 'nxb-', ...(platform !== 'win32' && { directory: '/tmp' }) });
        yield* fs.copy(NxWorkspace.dataDirectory(workspace, 'cpp'), join(data, 'workspace/cpp')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
        const variables = {
            ...Record.filter(env, (_, key) => !INHERITED.test(key)),
            NX_DAEMON: daemon,
            NX_WORKSPACE_DATA_DIRECTORY: join(data, 'workspace'),
            NX_CACHE_DIRECTORY: join(data, 'cache'),
            NX_SOCKET_DIR: socket,
            NX_TUI: 'false',
            NX_NO_CLOUD: 'true',
            NODE_COMPILE_CACHE: join(data, 'compile'),
            FORCE_COLOR: '0',
        };
        yield* Effect.addFinalizer(() => run(STOP_DAEMON, { env: variables, extendEnv: false }).pipe(Effect.orDie));
        return {
            dataDirectory: variables.NX_WORKSPACE_DATA_DIRECTORY,
            run: (args: readonly string[]) => run([execPath, NX, ...args], { env: variables, extendEnv: false }),
            measure: Effect.fnUntraced(function* ({ name, args, runs = 10, prepare, variables: added = {} }: { readonly name: string; readonly args: readonly string[]; readonly runs?: number; readonly prepare?: readonly string[]; readonly variables?: Record.ReadonlyRecord<string, string> }) {
                const directory = join(mode === 'profile' ? profiles : join(data, 'reports'), name.replaceAll(/[^\w.-]+/gu, '-'));
                const output = join(directory, 'output.txt');
                yield* fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })));
                const command = yield* Effect.fromResult(CommandLine.join([execPath, NX, ...args]));
                const prepared = yield* Effect.forEach(Array.fromNullishOr(prepare), (words) => Effect.fromResult(CommandLine.join(words)));
                const { stdout } = yield* run(['hyperfine', '--shell=none', '--style=none', `--runs=${mode === 'smoke' || mode === 'profile' ? 1 : runs}`, `--metrics=${Struct.keys(METRICS).join(',')}`, `--output=${output}`, '--export-json=-', ...prepared.map((words) => `--prepare=${words}`), command], {
                    env: {
                        ...variables,
                        ...added,
                        NX_PERF_LOGGING: directory,
                        ...(mode === 'profile' && { NX_PROFILE: join(directory, 'tasks.json'), NODE_OPTIONS: [...Array.fromNullishOr(env['NODE_OPTIONS']), '--cpu-prof', `--cpu-prof-dir=${directory}`].join(' ') }),
                    },
                    extendEnv: false,
                });
                const {
                    results: [{ measurements }],
                } = yield* Schema.decodeEffect(Measurements)(stdout);
                const server = yield* NxWorkspace.read(join(variables.NX_WORKSPACE_DATA_DIRECTORY, 'd/server-process.json')).pipe(Effect.flatMap((text) => text.pipe(Option.map(Schema.decodeEffect(ServerProcess)), Effect.transposeOption)));
                const resident = yield* server.pipe(
                    Option.map(({ processId }) =>
                        Effect.callback<number | undefined, Error>((resume) => {
                            const collector = new ProcessMetricsCollector();
                            collector.registerDaemonProcess(processId);
                            collector.subscribe((error, update) => {
                                collector.stopCollection();
                                resume(error === null ? Effect.succeed(update.processes.find((entry) => entry.pid === processId)?.memory) : Effect.fail(error));
                            });
                            collector.startCollection();
                            return Effect.sync(() => collector.stopCollection());
                        }).pipe(
                            Effect.flatMap((memory) => Effect.fromNullishOr(memory)),
                            Effect.mapError(NxError.from({ _tag: 'Missing', expected: `resident bytes of daemon ${processId}` }, name)),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const files = yield* NxWorkspace.list(directory);
                const reports = yield* Effect.forEach(
                    files.filter((file) => file.endsWith('_main.json')),
                    (file) => Effect.flatMap(fs.readFileString(join(directory, file)), Schema.decodeEffect(ProcessReport)),
                ).pipe(Effect.map(Array.filter((report) => report.command === args.join(' '))));
                const series = {
                    ...Record.map(METRICS, (meta, metric) => ({ ...meta, samples: measurements.flatMap((row) => Array.fromNullishOr(row[metric]?.value)) })),
                    gc: { unit: 'ms', budget: 'latency' as const, samples: reports.flatMap(({ gc }) => Array.fromNullishOr(gc?.totalMs)) },
                    daemon_resident: { unit: 'bytes', budget: 'ceiling' as const, samples: Option.toArray(resident) },
                    ...Record.map(
                        Array.groupBy(
                            reports.flatMap(Struct.get('entries')).filter((entry) => PLUGIN_SPAN.test(entry.name)),
                            Struct.get('name'),
                        ),
                        (spans) => ({ unit: 'ms', budget: 'latency' as const, samples: spans.map(Struct.get('durationMs')) }),
                    ),
                };
                const benchmark: (typeof Suite.Encoded)['benchmarks'][number] = {
                    name,
                    metrics: Record.getSomes(Record.map(series, ({ samples, ...meta }) => Option.map(Option.liftPredicate(samples, Array.isReadonlyArrayNonEmpty<number>), (held) => ({ ...meta, samples: held })))),
                };
                return { benchmark, reports, server: Option.map(server, Struct.get('processId')), output: yield* fs.readFileString(output) };
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { NxSession };
