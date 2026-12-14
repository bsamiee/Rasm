import { dirname, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Order, Record, Schema } from 'effect';
import { decodeBdnFullJson } from '#/executors/bench/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROFILES = ['default', 'smoke', 'proxy', 'analysis', 'simd', 'trace'] as const;
const FULL_REPORT = '-report-full.json';
const SAMPLE_MARKER = '-samples-';
const RUNTIME = ['alloc_bytes', 'alloc_count', 'gc_pause_ns', 'jit_ns', 'jit_methods'];
const REQUIRED = {
    trace: RUNTIME,
    default: [...RUNTIME, 'live_bytes', ...(['linux', 'darwin'].includes(platform) ? ['footprint_bytes', 'footprint_growth_bytes'] : []), ...(platform === 'darwin' && arch === 'arm64' ? ['instructions', 'cycles'] : [])],
};
const STDIO = { stdout: 'inherit', stderr: 'inherit' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runnable = (host?: string) => ({
    ecosystem: host ?? 'dotnet',
    profiles: Record.fromIterableWith(host === undefined ? PROFILES : PROFILES.filter((profile) => profile !== 'simd'), (profile) => [profile, true] as const),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            project: Schema.NonEmptyString.annotate({ description: 'MSBuild project file relative to the workspace root' }),
            configuration: Schema.NonEmptyString.annotate({ description: 'Optimized MSBuild configuration the benchmarks build and run in' }),
            frameworks: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'MSBuild target frameworks runnable on the current host' }),
            arguments: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'BenchmarkDotNet arguments the configuration states through MSBuild NxBenchArguments'),
            suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Gated suite name, the project name qualified by MSBuild NxBenchSuite' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where BenchmarkDotNet artifacts are written' }),
            benchHost: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional host runtime declared via MSBuild BenchHost property' }),
            profile: executor.defaulted(Schema.Literals(PROFILES), 'default', 'BenchmarkDotNet execution profile'),
            paired: executor.defaulted(Schema.Boolean, false, 'Compares alternating fresh processes from the merge base and current workspace'),
            baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures as its base'),
            noBuild: executor.defaulted(Schema.Boolean, false, 'Skips MSBuild before running benchmark projects'),
            ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, noiseFloorNs: 50, tailRatio: 0.1, allocTolerance: 0.01, allocToleranceBytes: 64 }),
        }).annotate({
            description: 'Runs BenchmarkDotNet with full reports, iteration samples, stored count baselines, and paired timing comparisons',
        }),
        function* ({ project, configuration, frameworks, arguments: stated, suite, outputDir, benchHost, profile, paired, baseRef, noBuild, __unparsed__: words, ...gating }, { root, project: node }) {
            const fs = yield* FileSystem.FileSystem;
            const artifactsDir = resolve(root, outputDir);
            const { ecosystem, profiles } = runnable(benchHost);
            yield* profiles[profile] === true ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `${profile} profile runs on headless dotnet benchmarks alone` }, node.name));
            yield* paired && (profile !== 'default' || words.length > 0) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'Paired timing requires the default profile and complete benchmark coverage' }, node.name)) : Effect.void;
            const suiteName = suite ?? node.name;
            yield* fs.makeDirectory(artifactsDir, { recursive: true });
            const output = yield* fs.makeTempDirectory({ directory: artifactsDir, prefix: 'run-' });
            const gate = yield* BenchGate.open({ root, project: node.data.root, ecosystem, suite: suiteName, diagnostic: paired || profile !== 'default', words, artifact: join(output, 'suite.json'), ...gating });
            const command = (at: string, framework: string) => {
                const file = resolve(at, project);
                return { argv: [file, '--configuration', configuration, '--framework', framework] as const, cwd: dirname(file) };
            };
            const build = (at: string) =>
                Effect.forEach(
                    noBuild ? [] : frameworks,
                    (framework) => {
                        const { argv, cwd } = command(at, framework);
                        return run(['dotnet', 'build', ...argv], { cwd, ...STDIO });
                    },
                    { discard: true },
                );
            const round = Effect.fnUntraced(function* (at: string, label: string) {
                const reports = yield* Effect.forEach(
                    frameworks,
                    Effect.fnUntraced(function* (framework) {
                        const folder = join(output, label, framework);
                        yield* fs.makeDirectory(folder, { recursive: true });
                        const { argv, cwd } = command(at, framework);
                        const program = ['dotnet', 'run', '--no-build', '--project', ...argv, '--', '--artifacts', folder, '--exporters', 'fulljson', ...stated, ...words] as const;
                        const invocation = platform === 'darwin' && profile !== 'smoke' ? (['caffeinate', '-dims', ...program] as const) : program;
                        yield* run(invocation, { cwd, env: { ARTIFACTS_DIR: folder, BENCH_PROFILE: profile }, ...STDIO });
                        const paths = yield* fs.glob(`**/{*${FULL_REPORT},*${SAMPLE_MARKER}*.json}`, { root: folder });
                        const grouped = Map.groupBy(paths, (path) => path.slice(0, path.endsWith(FULL_REPORT) ? -FULL_REPORT.length : path.lastIndexOf(SAMPLE_MARKER)));
                        yield* grouped.size > 0 ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: `${folder}/**/*${FULL_REPORT}` }, node.name));
                        const read = (relative: string) => Effect.map(fs.readFileString(join(folder, relative)), (text) => ({ file: join(folder, relative), text }));
                        return yield* Effect.forEach(
                            [...grouped].toSorted(([left], [right]) => Order.String(left, right)),
                            Effect.fnUntraced(function* ([prefix, files]) {
                                const report = `${prefix}${FULL_REPORT}`;
                                yield* files.includes(report) ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet iteration files have no matching Full JSON report', findings: [join(folder, report)] }, node.name));
                                const [doc, companions] = yield* Effect.all([
                                    read(report),
                                    Effect.forEach(
                                        files.filter((file) => file !== report),
                                        read,
                                    ),
                                ]);
                                return { ...doc, companions, ...(frameworks.length > 1 && { framework }) };
                            }),
                        );
                    }),
                );
                const required = profile === 'default' || profile === 'trace' ? REQUIRED[profile] : [];
                const measured = yield* decodeBdnFullJson(reports.flat(), { ecosystem, suiteName, includeJob: profile === 'simd', required });
                yield* Effect.forEach(
                    required.length === 0 ? [] : ['nettrace', 'runtime.json'],
                    Effect.fnUntraced(function* (extension) {
                        const directory = join(output, label);
                        const files = yield* fs.glob(`**/*.${extension}`, { root: directory });
                        const populated = yield* Effect.filter(files, (file) => fs.stat(join(directory, file)).pipe(Effect.map(({ size }) => size > 0n)));
                        yield* files.length === measured.benchmarks.length && populated.length === files.length
                            ? Effect.void
                            : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `Expected ${measured.benchmarks.length} nonempty *.${extension} files, found ${populated.length} nonempty of ${files.length}` }, directory));
                    }),
                    { discard: true },
                );
                return measured;
            });
            yield* build(root);
            yield* paired
                ? BenchGate.base({ root, ref: baseRef }).pipe(
                      Effect.tap(({ tree }) => build(tree)),
                      Effect.flatMap(({ tree, sha }) => gate.paired({ base: (index) => round(tree, `base-${index}`), head: (index) => round(root, `head-${index}`), baseCommit: sha })),
                  )
                : gate.measure((index) => round(root, `head-${index}`));
        },
    ),
    { runnable },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
