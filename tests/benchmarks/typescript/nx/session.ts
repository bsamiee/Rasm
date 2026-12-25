import { rm } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import process, { execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Record, Schema } from 'effect';
import { CommandLine } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const FALLBACK_NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const INHERITED = /^NODE_(?:DISABLE_)?COMPILE_CACHE$|^NX_(?:PERF_LOGGING$|PROFILE$|SELF_HOSTED_REMOTE_CACHE_)/v;
const PERF_REPORT_FILE = /^(?:\d+_main|nx-perf-.+)\.json$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const ProcessReport = Schema.fromJsonString(Schema.Struct({ role: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('main'))), command: Schema.String, entries: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const openNxSession = Effect.fnUntraced(function* ({ workspace, mode, profiles }: { readonly workspace: string; readonly mode: 'compare' | 'profile'; readonly profiles: string }) {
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
    const variables = { ...Record.filter(process.env, (_, key) => key !== 'NO_COLOR' && !INHERITED.test(key)), NX_DAEMON: 'false', ...directories, NX_SOCKET_DIR: socket, NX_TUI: 'false', NX_NO_CLOUD: 'true', NODE_COMPILE_CACHE: join(data, 'compile'), FORCE_COLOR: '0' };
    return {
        dataDirectory: variables.NX_WORKSPACE_DATA_DIRECTORY,
        cacheDirectory: variables.NX_CACHE_DIRECTORY,
        run: (args: readonly string[], added: Record.ReadonlyRecord<string, string> = {}) => run([...nx, ...args], { cwd: workspace, env: { ...variables, ...added }, extendEnv: false }),
        measure: Effect.fnUntraced(function* ({ name, args, prepare, variables: added = {} }: { readonly name: string; readonly args: readonly string[]; readonly prepare?: readonly string[]; readonly variables?: Record.ReadonlyRecord<string, string> }) {
            const directory = join(reportsRoot, name.replaceAll(/[^\w\-.]+/gv, '-'));
            const output = join(directory, 'output.txt');
            yield* fs.remove(directory, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(directory, { recursive: true })));
            const prepared = yield* prepare === undefined ? Effect.succeedNone : CommandLine.join(prepare).pipe(Effect.fromResult, Effect.asSome);
            const processed = yield* Hyperfine.measure([...nx, ...args], {
                name,
                runs: 1,
                output,
                prepare: Option.getOrUndefined(prepared),
                cwd: workspace,
                env: { ...variables, ...added, NX_PERF_LOGGING: directory, ...(profiling && { NX_PROFILE: join(directory, 'tasks.json'), NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--cpu-prof', `--cpu-prof-dir=${directory}`].join(' ') }) },
            });
            const command = args.join(' ');
            const reports = yield* NxWorkspace.list(directory).pipe(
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
