import { existsSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Predicate, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCH_OPTIONS = { baselinesPath: 'tests/benchmarks/baselines', ledgerPath: 'tests/benchmarks/ledger/decision.tsv' } as const;
const PACKAGE = 'tests/benchmarks/swift';
const COMPILER = 'swift-driver version: 1.168.6 Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)';
const BENCHMARK_WORKSPACE = {
    '.gitignore': '.cache/\n.nx/\nnode_modules/\nswift-args.log\n',
    'packages/core/Package.swift': `${Fixture.TOOLS}let package = Package(
    name: "CorePkg",
    platforms: [.macOS(.v27)],
    products: [.library(name: "Core", targets: ["Core"])],
    targets: [.target(name: "Core")]
)\n`,
    'packages/core/Sources/Core/Core.swift': 'public let coreValue = 42\n',
    'packages/bench-plugin/Package.swift': `${Fixture.TOOLS}let package = Package(
    name: "BenchmarkSupport",
    platforms: [.macOS(.v27)],
    products: [.plugin(name: "BenchmarkPlugin", targets: ["BenchmarkPlugin"])],
    targets: [.plugin(name: "BenchmarkPlugin", capability: .buildTool(), path: "Plugins/BenchmarkPlugin")]
)\n`,
    'packages/bench-plugin/Plugins/BenchmarkPlugin/Plugin.swift': 'import PackagePlugin\n@main struct BenchmarkPlugin: BuildToolPlugin { func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] { [] } }\n',
    [`${PACKAGE}/Package.swift`]: `${Fixture.TOOLS}let package = Package(
    name: "swift-benchmarks",
    platforms: [.macOS(.v27)],
    products: [.executable(name: "SmoothnessHost", targets: ["SmoothnessHost"])],
    dependencies: [
        .package(path: "../../../packages/core"),
        .package(path: "../../../packages/bench-plugin"),
    ],
    targets: [
        .executableTarget(
            name: "CoreBenchmarks",
            dependencies: [.product(name: "Core", package: "core")],
            path: "Benchmarks/CoreBenchmarks",
            plugins: [.plugin(name: "BenchmarkPlugin", package: "bench-plugin")]
        ),
        .executableTarget(
            name: "SmoothnessHost",
            dependencies: [.product(name: "Core", package: "core")],
            path: "Sources/SmoothnessHost"
        ),
    ]
)\n`,
    [`${PACKAGE}/Benchmarks/CoreBenchmarks/main.swift`]: 'import Core\nprint(coreValue)\n',
    [`${PACKAGE}/Sources/SmoothnessHost/main.swift`]: 'import Core\nprint(coreValue)\n',
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Swift benchmark package inference and gate configurations', () => {
    it('routes benchmark executables to timed and counted builds with separate scratch paths and committed baselines', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin, BENCH_OPTIONS);
        const packaged = graph.nodes['swift-benchmarks']?.data;
        const suite = graph.nodes['CoreBenchmarks']?.data;
        const benchTarget = suite?.targets?.['bench'];
        const benchInputs = new Set((benchTarget?.inputs ?? []).filter(Predicate.isString));
        const options = (project: string, configuration?: string) => Workspace.targetOptions(bench.options, { graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const [build, counted, gated, update, smoke, stacks, smoothness] = await Promise.all([
            Workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'build' }),
            Workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'build', configuration: 'counted' }),
            options('CoreBenchmarks'),
            options('CoreBenchmarks', 'update'),
            options('CoreBenchmarks', 'smoke'),
            options('CoreBenchmarks', 'stacks'),
            options('SmoothnessHost'),
        ]);
        const buildArgs = new Set(build.runs.flat());
        const countedArgs = new Set(counted.runs.flat());
        const host: unknown = suite?.metadata?.['host'];

        expect({
            suites: ['CoreBenchmarks', 'SmoothnessHost'].filter((name) => name in graph.nodes),
            packageTargets: ['check', 'install', 'pack', 'bench'].filter((name) => name in (packaged?.targets ?? {})),
            suiteTargets: Record.keys(suite?.targets ?? {}).toSorted(),
            companionTargets: Record.keys(graph.nodes['SmoothnessHost']?.data.targets ?? {}).toSorted(),
            releaseBuild: ['--configuration', 'release', '--product', 'CoreBenchmarks'].every((flag) => buildArgs.has(flag)) && !buildArgs.has('--traits'),
            countedBuild: ['--traits', 'AllocationCounting', '--product', 'CoreBenchmarks'].every((flag) => countedArgs.has(flag)) && countedArgs.values().some((flag) => flag.endsWith('.build-AllocationCounting')),
            suiteRoot: suite?.root,
            tags: suite?.tags,
            host,
            executor: benchTarget?.executor,
            cache: benchTarget?.cache,
            parallelism: benchTarget?.parallelism,
            configurationNames: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
            hasCoreSourceInput: benchInputs.has('{workspaceRoot}/packages/core/Sources/Core/**/*'),
            hasCoreEdge: (graph.dependencies['CoreBenchmarks'] ?? []).some(({ target, type }) => target === 'Core' && type === 'implicit'),
            hasSuiteEdge: (graph.dependencies['swift-benchmarks'] ?? []).some(({ target }) => target === 'CoreBenchmarks'),
            gated,
            update,
            smoke,
            stacks,
            smoothness,
        }).toMatchObject({
            suites: ['CoreBenchmarks', 'SmoothnessHost'],
            packageTargets: [],
            suiteTargets: ['bench', 'build'],
            companionTargets: ['bench', 'build'],
            releaseBuild: true,
            countedBuild: true,
            suiteRoot: `${PACKAGE}/Benchmarks/CoreBenchmarks`,
            tags: [],
            host: undefined,
            executor: '@rasm/nx-swift:bench',
            cache: undefined,
            parallelism: false,
            configurationNames: ['paired', 'smoke', 'stacks', 'update', 'update-force'],
            hasCoreSourceInput: true,
            hasCoreEdge: true,
            hasSuiteEdge: true,
            gated: { packagePath: PACKAGE, target: 'CoreBenchmarks', baselinesDir: 'tests/benchmarks/baselines', ledgerPath: 'tests/benchmarks/ledger/decision.tsv' },
            update: { packagePath: PACKAGE, target: 'CoreBenchmarks', updateBaseline: true },
            smoke: { packagePath: PACKAGE, target: 'CoreBenchmarks', mode: 'smoke' },
            stacks: { packagePath: PACKAGE, target: 'CoreBenchmarks', mode: 'stacks' },
            smoothness: { packagePath: PACKAGE, mode: 'executable', executable: 'SmoothnessHost' },
        });
    });

    it('plans count, paired, smoke, stacks, and companion runs with their own scratch paths', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin, BENCH_OPTIONS);
        const task = (configuration?: string, project = 'CoreBenchmarks') => ({ graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const samples = join(workspace.root, '.artifacts/swift/CoreBenchmarks/samples');
        const cas = join(workspace.root, '.cache/xcode/CAS');
        await workspace.execute(bench, task(), { dryRun: true, outputDir: '.artifacts/swift/CoreBenchmarks' });
        await workspace.execute(bench, task('paired'), { dryRun: true, baseRef: 'main' });
        await workspace.execute(bench, task('smoke'), { dryRun: true, __unparsed__: ['--filter', 'blur'] });
        await workspace.execute(bench, task('stacks'), { dryRun: true, target: 'EncodingBenchmarks' });
        await workspace.execute(bench, task(undefined, 'SmoothnessHost'), { dryRun: true });
        const planned = log.mock.calls
            .map((call) => String(call.at(-1)))
            .filter((line) => line.startsWith('would '))
            .map((line) =>
                line
                    .replace(/--scratch-path \S+\/tests\/benchmarks\/swift\/\.build(?<trait>\S*) /u, '--scratch-path <scratch>$<trait> ')
                    .replaceAll(`--enable-build-caching --build-cache-path ${cas} --build-cache-size-limit 4G --enable-build-cache-prefix-mapping `, '<cas> ')
                    .replaceAll(samples, '<samples>')
                    .replace(/--path \/\S+/u, '--path <temporary>'),
            );
        log.mockRestore();
        const exported = '--format histogramSamples --time-units nanoseconds --no-progress --quiet';
        const { buildCachePath } = await Workspace.targetOptions(bench.options, { graph, project: 'CoreBenchmarks', target: 'bench' });
        const cached = buildCachePath === undefined ? '' : '<cas> ';

        expect(planned).toStrictEqual([
            `would run: BENCHMARK_MODE=instructions swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions ${cached}benchmark ${exported} --path <samples>/instructions --target CoreBenchmarks`,
            `would run: BENCHMARK_MODE=counted swift package --traits AllocationCounting --disable-sandbox --scratch-path <scratch>-AllocationCounting --force-resolved-versions ${cached}benchmark ${exported} --path <samples>/counted --target CoreBenchmarks`,
            'would compare Swift timing at HEAD and its merge base with main',
            `would run: BENCHMARK_MODE=smoke swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions ${cached}benchmark ${exported} --path <temporary> --target CoreBenchmarks --filter blur`,
            `would run: BENCHMARK_MODE=counted swift package --traits AllocationCounting --disable-sandbox --scratch-path <scratch>-AllocationCounting --force-resolved-versions ${cached}benchmark --allocation-stacks --target EncodingBenchmarks`,
            `would run: swift run --scratch-path <scratch> --force-resolved-versions ${cached}-c release SmoothnessHost`,
        ]);
    });
});

describe('@rasm/nx-swift:bench executor', () => {
    it('measures and gates complete Swift exports with canonical metrics, separate rounds, and one sample per smoke case', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin, BENCH_OPTIONS);
        const task = (configuration?: string, project = 'CoreBenchmarks') => ({ graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const argsLog = join(workspace.root, 'swift-args.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            swift: [
                `printf '%s|%s\\n' "$PWD" "$*" >> "${argsLog}"`,
                `case "$1" in --version) printf '%s\\nTarget: arm64-apple-macosx27.2.0\\n' "\${FIXTURE_SWIFT_VERSION:-${COMPILER}}"; exit 0 ;; esac`,
                'out=""',
                'while [ $# -gt 0 ]; do case "$1" in --path) out="$2"; shift 2 ;; *) shift ;; esac; done',
                '[ -z "$out" ] && exit 0',
                'mkdir -p "$out"',
                'run="$out/Current_run.CoreBenchmarks.Basic_n=16"',
                'wall=1000',
                `[ "$PWD" != "${workspace.root}/${PACKAGE}" ] || wall="\${FIXTURE_WALL_NS:-1000}"`,
                'case "$BENCHMARK_MODE" in',
                `timed) [ -n "\${FIXTURE_REFUSAL:-}" ] && { printf 'refused: %s\\n' "$FIXTURE_REFUSAL" >&2; exit 3; }`,
                `    [ -n "\${FIXTURE_FAILED:-}" ] && printf 'The following benchmarks failed: \\n\\nCoreBenchmarks/%s\\nWriting to %s\\n' "$FIXTURE_FAILED" "$out"`,
                `    [ -n "\${FIXTURE_EXPORT_FAILED:-}" ] && printf 'Failed to write to file %s [no space left on device]\\n' "$run.wallClock.histogram.samples.tsv"`,
                `    { printf 'Time (wall clock) (ns)\\n'; seq "$wall" "$((wall + 19))"; } > "$run.wallClock.histogram.samples.tsv"`,
                `    { printf 'Throughput (# / s) (#)\\n'; seq 1 20; } > "$run.throughput.histogram.samples.tsv"`,
                `    { printf 'Time (CPU total) (ns)\\n'; seq 750 769; } > "$run.cpuTotal.histogram.samples.tsv"`,
                `    [ "\${FIXTURE_DROP_GPU:-}" = "\${out##*/}" ] || { printf '%s\\n' "\${FIXTURE_GPU_HEADER:-gpu_ns }"; seq 500 519; } > "$run.gpu_ns.histogram.samples.tsv"`,
                `    [ "\${FIXTURE_BASE_SUITE:-}" != "\${out##*/}" ] || for metric in wallClock cpuTotal; do cp "$run.$metric.histogram.samples.tsv" "$out/Current_run.PreviousBenchmarks.Basic_n=16.$metric.histogram.samples.tsv"; done ;;`,
                `smoke) { printf 'Time (wall clock) (ns)\\n'; seq "$wall" "$((wall + \${FIXTURE_EXTRA_SMOKE:-0}))"; } > "$run.wallClock.histogram.samples.tsv" ;;`,
                `counted) { printf '%s\\n' "\${FIXTURE_MALLOC_HEADER:-Malloc (total) }"; printf '%s\\n' "\${FIXTURE_ALLOC_COUNT:-400}"; } > "$run.mallocCountTotal.histogram.samples.tsv"`,
                `    { printf 'Malloc bytes \\n'; printf '8192\\n'; } > "$run.mallocBytesCount.histogram.samples.tsv"`,
                `    { printf 'Retained bytes \\n'; printf '%s\\n' "\${FIXTURE_LIVE_BYTES:-0}"; } > "$run.memoryLeakedBytes.histogram.samples.tsv"`,
                `    for metric in retainCount releaseCount retainReleaseDelta; do printf '%s \\n0\\n' "$metric" > "$run.$metric.histogram.samples.tsv"; done ;;`,
                `instructions) { printf 'Instructions \\n'; seq 10000 10019; } > "$run.instructions.histogram.samples.tsv" ;;`,
                'esac',
            ].join('\n'),
        });
        const baselinePath = join(workspace.root, 'tests/benchmarks/baselines/swift', `${platform}-${arch}-${availableParallelism()}`, encodeURIComponent(COMPILER).replaceAll('.', '%2E'), 'CoreBenchmarks.json');

        const smoke = await workspace.execute(bench, task('smoke'));
        const ungated = existsSync(baselinePath);
        const missing = await workspace.execute(bench, task()).catch((error: unknown) => error);
        const updated = await workspace.execute(bench, task('update'));
        workspace.committed();
        const recorded = readFileSync(baselinePath, 'utf-8');
        const steady = await workspace.execute(bench, task());
        vi.stubEnv('FIXTURE_SWIFT_VERSION', 'Apple Swift version 6.5');
        const newCompiler = await workspace.execute(bench, task()).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_SWIFT_VERSION', COMPILER);

        vi.stubEnv('FIXTURE_WALL_NS', '1400');
        const slowCheck = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_WALL_NS', '1000');
        vi.stubEnv('FIXTURE_GPU_HEADER', 'gpu_ns (#)');
        const countLabeledGPU = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_GPU_HEADER', 'gpu_ns ');
        vi.stubEnv('FIXTURE_EXPORT_FAILED', '1');
        const incompleteWrite = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_EXPORT_FAILED', '');
        vi.stubEnv('FIXTURE_ALLOC_COUNT', '0x190');
        const hexadecimalCount = await workspace.execute(bench, task()).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_ALLOC_COUNT', '800');
        const costlyUpdate = await workspace.execute(bench, task('update')).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_ALLOC_COUNT', '400');

        vi.stubEnv('FIXTURE_LIVE_BYTES', '1');
        const leakCheck = await workspace.execute(bench, task()).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_LIVE_BYTES', '0');

        vi.stubEnv('FIXTURE_DROP_GPU', 'head-2');
        const missingRound = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_DROP_GPU', '');

        vi.stubEnv('FIXTURE_BASE_SUITE', 'base-1');
        const missingSuite = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_BASE_SUITE', '');

        vi.stubEnv('FIXTURE_EXTRA_SMOKE', '1');
        const excessSmoke = await workspace.execute(bench, task('smoke')).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_EXTRA_SMOKE', '0');

        vi.stubEnv('FIXTURE_MALLOC_HEADER', 'Malloc (total) (K)');
        const scaled = await workspace.execute(bench, task()).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_MALLOC_HEADER', 'Malloc (total) ');

        vi.stubEnv('FIXTURE_REFUSAL', 'host busy: thermal state 2, low power false');
        const hostRefused = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_REFUSAL', '');

        vi.stubEnv('FIXTURE_FAILED', 'Flaky (n: 4)');
        const failedRun = await workspace.execute(bench, task('paired'), { baseRef: 'HEAD' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_FAILED', '');

        const filteredUpdate = await workspace.execute(bench, task('update'), { __unparsed__: ['--filter', 'Basic'] }).catch((error: unknown) => error);
        const missingExecutable = await workspace.execute(bench, task(), { mode: 'executable' }).catch((error: unknown) => error);
        const companion = await workspace.execute(bench, task(undefined, 'SmoothnessHost'));
        vi.unstubAllEnvs();

        const stored = await Effect.runPromise(NxWorkspace.decode(Suite.Json, baselinePath)(recorded));
        const ledger = readFileSync(join(workspace.root, 'tests/benchmarks/ledger/decision.tsv'), 'utf-8');

        expect({
            smoke: smoke.success,
            ungated,
            missing: refused(/committed count baseline/u)(missing),
            updated: updated.success,
            steady: steady.success,
            newCompiler: refused(/committed count baseline/u)(newCompiler),
            metrics: Record.map(stored.benchmarks.find(({ name }) => name === 'Basic_n=16')?.metrics ?? {}, ({ samples, rounds, unit, budget }) => ({ first: samples[0], freshRounds: (rounds?.length ?? 0) > 1, unit, budget })),
            slowCheck: refused(/wall_ns.*median-regression/u)(slowCheck),
            countLabeledGPU: refused(/undecodable.*gpu_ns/u)(countLabeledGPU),
            incompleteWrite: refused(/failed to write to file.*no space left on device/iu)(incompleteWrite),
            hexadecimalCount: refused(/undecodable.*mallocCountTotal/u)(hexadecimalCount),
            costlyUpdate: refused(/alloc_count.*median-regression/u)(costlyUpdate),
            leakCheck: refused(/zero-tolerance/u)(leakCheck),
            missingRound: refused(/coverage, digest, or metric metadata changed between rounds/u)(missingRound),
            missingSuite: refused(/target disappeared from the candidate run.*PreviousBenchmarks/u)(missingSuite),
            excessSmoke: refused(/must record one measured iteration/u)(excessSmoke),
            scaled: refused(/undecodable/u)(scaled),
            hostRefused: refused(/refused by its host.*host busy/u)(hostRefused),
            failedRun: refused(/Flaky_\(n:_4\).*failed in (?:base|head)-1 run/u)(failedRun),
            filteredUpdate: refused(/not a partial one/u)(filteredUpdate),
            missingExecutable: refused(/executable option/u)(missingExecutable),
            companion: companion.success,
            companionRanInPackage: readFileSync(argsLog, 'utf-8')
                .trim()
                .split('\n')
                .at(-1)
                ?.replace(/--scratch-path \S+ /u, '--scratch-path <scratch> ')
                .replace(/--enable-build-caching --build-cache-path \S+ --build-cache-size-limit \S+ --enable-build-cache-prefix-mapping /u, '')
                .endsWith(`/${PACKAGE}|run --scratch-path <scratch> --force-resolved-versions -c release SmoothnessHost`),
            ledgerRecordedRejection: ledger.includes('\trevert\tmedian-regression') && ledger.includes('\trevert\tzero-tolerance'),
            baselineUntouched: readFileSync(baselinePath, 'utf-8') === recorded,
        }).toStrictEqual({
            smoke: true,
            ungated: false,
            missing: true,
            updated: true,
            steady: true,
            newCompiler: true,
            metrics: {
                instructions: { first: 10_000, freshRounds: true, unit: undefined, budget: 'instructions' },
                alloc_count: { first: 400, freshRounds: true, unit: undefined, budget: 'ceiling' },
                alloc_bytes: { first: 8192, freshRounds: true, unit: 'bytes', budget: 'ceiling' },
                live_bytes: { first: 0, freshRounds: true, unit: 'bytes', budget: 'zero-tolerance' },
                retain_count: { first: 0, freshRounds: true, unit: undefined, budget: 'ceiling' },
                release_count: { first: 0, freshRounds: true, unit: undefined, budget: 'ceiling' },
                retain_release_delta: { first: 0, freshRounds: true, unit: undefined, budget: 'zero-tolerance' },
            },
            slowCheck: true,
            countLabeledGPU: true,
            incompleteWrite: true,
            hexadecimalCount: true,
            costlyUpdate: true,
            leakCheck: true,
            missingRound: true,
            missingSuite: true,
            excessSmoke: true,
            scaled: true,
            hostRefused: true,
            failedRun: true,
            filteredUpdate: true,
            missingExecutable: true,
            companion: true,
            companionRanInPackage: true,
            ledgerRecordedRejection: true,
            baselineUntouched: true,
        });
    });
});
