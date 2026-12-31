import { dirname, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Function, Record, Result, Schema, String } from 'effect';
import { decodeBenchmarkDotNet } from '#/executors/bench/decode-benchmark-dotnet';
import { restoreExecutor } from '#/executors/restore/executor';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [VALUES] --------------------------------------------------------------------------

const FULL_REPORT = '-report-full.json';
const SAMPLES = '-samples-';

const RUNTIME_METRICS = ['alloc_bytes', 'alloc_count', 'gc_pause_ns', 'jit_ns', 'jit_methods'];
const UNCOMPARED = { compared: false, hosted: true, includeJob: false, required: Array.empty<string>() };

const PROFILES = {
    default: { ...UNCOMPARED, compared: true, required: [...RUNTIME_METRICS, 'live_bytes', ...(['linux', 'darwin'].includes(platform) ? ['footprint_bytes', 'footprint_growth_bytes'] : []), ...(platform === 'darwin' && arch === 'arm64' ? ['instructions', 'cycles'] : [])] },
    proxy: UNCOMPARED,
    analysis: UNCOMPARED,
    simd: { ...UNCOMPARED, hosted: false, includeJob: true },
    trace: { ...UNCOMPARED, required: RUNTIME_METRICS },
};

const STDIO = { stdout: 'inherit', stderr: 'inherit' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Checkout = { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const runnable = (host?: string) => ({ ecosystem: host ?? 'dotnet', profiles: Record.keys(PROFILES).filter((profile) => host === undefined || PROFILES[profile].hosted) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const benchExecutor = Object.assign(
    benchmarkExecutor(
        {
            description: 'Runs BenchmarkDotNet with full reports and iteration samples, comparing the default profile with the merge base in interleaved rounds',
            options: {
                project: Schema.NonEmptyString.annotate({ description: 'MSBuild project file relative to the workspace root' }),
                configuration: Schema.NonEmptyString.annotate({ description: 'Optimized MSBuild configuration the benchmarks build and run in' }),
                frameworks: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'MSBuild target frameworks runnable on the current host' }),
                arguments: executor.withDefault(Schema.Array(Schema.NonEmptyString), [], 'BenchmarkDotNet arguments the configuration states through MSBuild NxBenchArguments'),
                benchHost: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property' }),
                profile: executor.withDefault(Schema.Literals(Record.keys(PROFILES)), 'default', 'BenchmarkDotNet execution profile'),
            },
            thresholds: { noiseFloorNs: 50, tailRatio: 0, allocTolerance: 0.01, allocToleranceBytes: 64 },
        },
        Effect.fnUntraced(function* ({ project, configuration, frameworks, arguments: benchmarkArguments, benchHost, profile, __unparsed__: words }, context) {
            const { project: node } = context;
            yield* restoreExecutor.prepare(context);
            const fs = yield* FileSystem.FileSystem;
            const { ecosystem, profiles } = runnable(benchHost);
            yield* profiles.includes(profile) ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: `${profile} profile runs on headless dotnet benchmarks alone` }, node.name);
            const { compared, includeJob, required } = PROFILES[profile];
            const load = (file: string) => Effect.map(fs.readFileString(file), (text) => ({ file, text }));
            const collect = Effect.fnUntraced(function* ({ root, environment }: Checkout, folder: string, framework: string) {
                yield* fs.makeDirectory(folder);
                const manifest = resolve(root, project);
                const program = [...(yield* MsbuildAnalyzer.sdk(root)).cli, 'run', '--no-build', '--project', manifest, '--configuration', configuration, '--framework', framework, '--', '--artifacts', folder, '--exporters', 'fulljson', ...benchmarkArguments, ...words] as const;
                yield* runProcess(platform === 'darwin' ? ['caffeinate', '-dims', ...program] : program, { cwd: dirname(manifest), env: { ...environment, NX_WORKSPACE_ROOT: root, ARTIFACTS_DIR: folder, BENCH_PROFILE: profile }, ...STDIO });
                const files = (yield* fs.glob(`**/{*${FULL_REPORT},*${SAMPLES}*.json}`, { root: folder })).map((path) => join(folder, path)).toSorted();
                const [reports, samples] = Array.partition(files, Result.liftPredicate(String.endsWith(FULL_REPORT), Function.identity));
                const samplesOf = (report: string) => samples.filter((file) => file.startsWith(`${report.slice(0, -FULL_REPORT.length)}${SAMPLES}`));
                const orphans = Array.difference(samples, reports.flatMap(samplesOf));
                yield* reports.length > 0 && orphans.length === 0 ? Effect.void : BenchmarkError.of({ _tag: 'Missing', expected: `${folder}/**/*${FULL_REPORT}`, searched: orphans }, node.name);
                return yield* Effect.forEach(reports, (report) => Effect.map(Effect.all([load(report), Effect.forEach(samplesOf(report), load)]), ([full, reportSamples]) => ({ ...full, samples: reportSamples, ...(frameworks.length > 1 && { framework }) })));
            });
            const traced = Effect.fnUntraced(function* (folder: string, expected: number, extension: string) {
                const files = yield* fs.glob(`**/*.${extension}`, { root: folder });
                const populated = yield* Effect.filter(files, (file) => Effect.map(fs.stat(join(folder, file)), ({ size }) => size > 0n), { concurrency: 'unbounded' });
                yield* files.length === expected && populated.length === expected ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: `Expected ${expected} nonempty *.${extension} files, found ${populated.length} nonempty of ${files.length}` }, folder);
            });
            const measure = Effect.fnUntraced(function* (checkout: Checkout, folder: string) {
                const reports = yield* Effect.forEach(frameworks, (framework) => collect(checkout, join(folder, framework), framework));
                const measured = yield* decodeBenchmarkDotNet(reports.flat(), { includeJob, required });
                yield* Effect.forEach(required.length === 0 ? [] : ['nettrace', 'runtime.json'], (extension) => traced(folder, measured.benchmarks.length, extension), { concurrency: 'unbounded', discard: true });
                return measured;
            });
            return { ecosystem, compared, prepare: (checkout) => Effect.succeed(({ folder }) => measure(checkout, folder)) };
        }),
    ),
    { runnable },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchExecutor };
