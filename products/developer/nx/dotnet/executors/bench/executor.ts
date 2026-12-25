import { dirname, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Order, type Record, Schema } from 'effect';
import { decodeBdnFullJson } from '#/executors/bench/decode';
import { restore } from '#/executors/restore/executor';

// --- [VALUES] --------------------------------------------------------------------------

const PROFILES = ['default', 'proxy', 'analysis', 'simd', 'trace'] as const;
const FULL_REPORT = '-report-full.json';
const SAMPLE_MARKER = '-samples-';
const RUNTIME = ['alloc_bytes', 'alloc_count', 'gc_pause_ns', 'jit_ns', 'jit_methods'];
const REQUIRED: Partial<Record<(typeof PROFILES)[number], readonly string[]>> = { trace: RUNTIME, default: [...RUNTIME, 'live_bytes', ...(['linux', 'darwin'].includes(platform) ? ['footprint_bytes', 'footprint_growth_bytes'] : []), ...(platform === 'darwin' && arch === 'arm64' ? ['instructions', 'cycles'] : [])] };
const STDIO = { stdout: 'inherit', stderr: 'inherit' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runnable = (host?: string) => ({ ecosystem: host ?? 'dotnet', profiles: PROFILES.filter((profile) => host === undefined || profile !== 'simd') });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = Object.assign(
    benchmarkExecutor(
        {
            description: 'Runs BenchmarkDotNet with full reports and iteration samples, comparing the default profile with the merge base in interleaved rounds',
            options: {
                project: Schema.NonEmptyString.annotate({ description: 'MSBuild project file relative to the workspace root' }),
                configuration: Schema.NonEmptyString.annotate({ description: 'Optimized MSBuild configuration the benchmarks build and run in' }),
                frameworks: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'MSBuild target frameworks runnable on the current host' }),
                arguments: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'BenchmarkDotNet arguments the configuration states through MSBuild NxBenchArguments'),
                benchHost: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property' }),
                profile: executor.defaulted(Schema.Literals(PROFILES), 'default', 'BenchmarkDotNet execution profile'),
            },
            thresholds: { noiseFloorNs: 50, allocTolerance: 0.01, allocToleranceBytes: 64 },
        },
        function* ({ project, configuration, frameworks, arguments: stated, benchHost, profile, __unparsed__: words }, context) {
            const node = context.project;
            yield* restore.prepare(context);
            const fs = yield* FileSystem.FileSystem;
            const { ecosystem, profiles } = runnable(benchHost);
            yield* profiles.includes(profile) ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: `${profile} profile runs on headless dotnet benchmarks alone` }, node.name);
            const required = REQUIRED[profile] ?? [];
            const measure = Effect.fnUntraced(function* ({ root, environment }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, { folder: directory }: { readonly folder: string }) {
                const reports = yield* Effect.forEach(
                    frameworks,
                    Effect.fnUntraced(function* (framework) {
                        const folder = join(directory, framework);
                        yield* fs.makeDirectory(folder, { recursive: true });
                        const manifest = resolve(root, project);
                        const program = ['dotnet', 'run', '--no-build', '--project', manifest, '--configuration', configuration, '--framework', framework, '--', '--artifacts', folder, '--exporters', 'fulljson', ...stated, ...words] as const;
                        const invocation = platform === 'darwin' ? (['caffeinate', '-dims', ...program] as const) : program;
                        yield* runProcess(invocation, { cwd: dirname(manifest), env: { ...environment, NX_WORKSPACE_ROOT: root, ARTIFACTS_DIR: folder, BENCH_PROFILE: profile }, ...STDIO });
                        const paths = yield* fs.glob(`**/{*${FULL_REPORT},*${SAMPLE_MARKER}*.json}`, { root: folder });
                        const grouped = Map.groupBy(
                            paths.values().map((path) => join(folder, path)),
                            (path) => path.slice(0, path.endsWith(FULL_REPORT) ? -FULL_REPORT.length : path.lastIndexOf(SAMPLE_MARKER)),
                        );
                        yield* grouped.size > 0 ? Effect.void : BenchmarkError.of({ _tag: 'Missing', expected: `${folder}/**/*${FULL_REPORT}` }, node.name);
                        return yield* Effect.forEach(
                            [...grouped].toSorted(([left], [right]) => Order.String(left, right)),
                            Effect.fnUntraced(function* ([prefix, files]) {
                                const report = `${prefix}${FULL_REPORT}`;
                                const [doc, ...companions] = yield* files.includes(report)
                                    ? Effect.forEach(
                                          Array.prepend(
                                              Array.filter(files, (file) => file !== report),
                                              report,
                                          ),
                                          (file) => Effect.map(fs.readFileString(file), (text) => ({ file, text })),
                                          { concurrency: 'unbounded' },
                                      )
                                    : BenchmarkError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet iteration files have no matching Full JSON report', findings: [report] }, node.name);
                                return { ...doc, companions, ...(frameworks.length > 1 && { framework }) };
                            }),
                        );
                    }),
                );
                const measured = yield* decodeBdnFullJson(reports.flat(), { includeJob: profile === 'simd', required });
                yield* required.length === 0
                    ? Effect.void
                    : Effect.forEach(
                          ['nettrace', 'runtime.json'],
                          Effect.fnUntraced(function* (extension) {
                              const files = yield* fs.glob(`**/*.${extension}`, { root: directory });
                              const populated = yield* Effect.filter(files, (file) => fs.stat(join(directory, file)).pipe(Effect.map(({ size }) => size > 0n)), { concurrency: 'unbounded' });
                              yield* files.length === measured.benchmarks.length && populated.length === files.length ? Effect.void : BenchmarkError.of({ _tag: 'Refused', detail: `Expected ${measured.benchmarks.length} nonempty *.${extension} files, found ${populated.length} nonempty of ${files.length}` }, directory);
                          }),
                          { concurrency: 'unbounded', discard: true },
                      );
                return measured;
            });
            return { ecosystem, compared: profile === 'default', prepare: Effect.succeed, measure };
        },
    ),
    { runnable },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
