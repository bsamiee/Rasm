import { rm } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import process, { execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { hyperfine } from '@rasm/benchmark/hyperfine';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Option, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FALLBACK_NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const INHERITED = /^NODE_(?:DISABLE_)?COMPILE_CACHE$|^NX_(?:PERF_LOGGING$|PROFILE$|SELF_HOSTED_REMOTE_CACHE_)|^OTEL_/v;
const PERF_REPORT_FILE = /^(?:\d+_main|nx-perf-.+)\.json$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Listed = Schema.Struct({ file: Schema.NonEmptyString, hash: Schema.NonEmptyString });
const FileMap = Schema.fromJsonString(Schema.Struct({ fileMap: Schema.Struct({ projectFileMap: Schema.Record(Schema.String, Schema.Array(Listed)) }) }));

const Target = Schema.Struct({ cache: Schema.optionalKey(Schema.Boolean), executor: Schema.optionalKey(Schema.String) });

const Node = Schema.Struct({
    name: Schema.String,
    data: Schema.Struct({
        root: Schema.String,
        targets: Schema.optionalKey(Schema.Record(Schema.String, Target)),
        metadata: Schema.optionalKey(Schema.Struct({ host: Schema.optionalKey(Schema.String), platforms: Schema.optionalKey(Schema.Array(Schema.String)), technologies: Schema.optionalKey(Schema.Array(Schema.String)) })),
    }),
});

const Graph = Schema.fromJsonString(Schema.Struct({ graph: Schema.Struct({ nodes: Schema.Record(Schema.String, Node), dependencies: Schema.Record(Schema.String, Schema.Array(Schema.Struct({ target: Schema.String }))) }) }));

const ProcessReport = Schema.fromJsonString(Schema.Struct({ role: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('main'))), command: Schema.String, entries: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const openNxSession = Effect.fnUntraced(function* ({ workspace, environment, mode, profiles }: { readonly workspace: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly mode: 'compare' | 'profile'; readonly profiles: string }) {
    const fs = yield* FileSystem.FileSystem;
    const nxBin = Option.liftThrowable(() => createRequire(join(workspace, 'package.json')).resolve('nx/bin/nx'))().pipe(Option.getOrElse(() => FALLBACK_NX));
    const nx = [execPath, nxBin] as const;
    const removeDir = (dir: string) => Effect.tryPromise({ try: () => rm(dir, { recursive: true, force: true, maxRetries: 10 }), catch: NxError.from({ _tag: 'Unavailable' }, dir) }).pipe(Effect.orDie);
    const data = yield* Effect.acquireRelease(fs.makeTempDirectory({ prefix: 'nx-bench-' }), removeDir);
    const socket = yield* Effect.acquireRelease(fs.makeTempDirectory({ prefix: 'nxb-', ...(platform !== 'win32' && { directory: '/tmp' }) }), removeDir);
    const profiling = mode === 'profile';
    const reportsRoot = profiling ? profiles : join(data, 'reports');
    const directories = NxWorkspace.isolatedDirectories(data);
    yield* fs.copy(NxWorkspace.dataDirectory(workspace, 'cpp'), join(directories.NX_WORKSPACE_DATA_DIRECTORY, 'cpp')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
    const variables = { ...Record.filter({ ...process.env, ...environment }, (_, key) => key !== 'NO_COLOR' && !INHERITED.test(key)), NX_DAEMON: 'false', ...directories, NX_SOCKET_DIR: socket, NX_TUI: 'false', NX_NO_CLOUD: 'true', NODE_COMPILE_CACHE: join(data, 'compile'), FORCE_COLOR: '0' };
    const nxRun = (args: readonly string[], added: Record.ReadonlyRecord<string, string> = {}) => runProcess([...nx, ...args], { cwd: workspace, env: { ...variables, ...added }, extendEnv: false });
    const files = fs.readFileString(join(variables.NX_WORKSPACE_DATA_DIRECTORY, 'file-map.json')).pipe(
        Effect.flatMap(Schema.decodeEffect(FileMap)),
        Effect.map(({ fileMap }) => fileMap.projectFileMap),
    );
    const graph = Effect.gen(function* () {
        const output = join(data, 'graph.json');
        yield* Effect.andThen(nxRun(['show', 'projects']), nxRun(['graph', `--file=${output}`]));
        const { nodes, dependencies } = (yield* Effect.flatMap(fs.readFileString(output), Schema.decodeEffect(Graph))).graph;
        return { nodes, dependencies, files: yield* files };
    });
    return {
        cacheDirectory: variables.NX_CACHE_DIRECTORY,
        run: nxRun,
        files,
        graph,
        measure: Effect.fnUntraced(function* ({ name, args, prepare, variables: added = {} }: { readonly name: string; readonly args: readonly string[]; readonly prepare?: readonly [string, ...string[]]; readonly variables?: Record.ReadonlyRecord<string, string> }) {
            const directory = join(reportsRoot, name.replaceAll(/[^\w\-.]+/gv, '-'));
            const output = join(directory, 'output.txt');
            yield* fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })));
            const processed = yield* hyperfine([...nx, ...args], {
                name,
                runs: 1,
                output,
                prepare,
                cwd: workspace,
                env: { ...variables, ...added, NX_PERF_LOGGING: directory, ...(profiling && { NX_PROFILE: join(directory, 'tasks.json'), NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--cpu-prof', `--cpu-prof-dir=${directory}`].join(' ') }) },
            });
            const command = args.join(' ');
            const reports = yield* NxWorkspace.listOptional(directory).pipe(
                Effect.map(Array.filter((file) => PERF_REPORT_FILE.test(file))),
                Effect.flatMap(Effect.forEach((file) => NxWorkspace.decodeFile(ProcessReport, file, { root: directory }))),
                Effect.map(Array.filter((report) => report.role === 'main' && report.command === command)),
            );
            const failures = processed.flatMap(({ error }) => Array.fromNullishOr(error));
            const benchmark = { name, metrics: Record.fromEntries(processed.flatMap(({ metrics }) => Record.toEntries(metrics))), ...(failures.length > 0 && { error: failures.join('; ') }) };
            return { benchmark, reports, output: yield* fs.readFileString(output) };
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openNxSession };
