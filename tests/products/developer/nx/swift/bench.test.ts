import { execFileSync } from 'node:child_process';
import { chmodSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { env } from 'node:process';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_WORKSPACE = {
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
    'benches/Package.swift': `${Fixture.TOOLS}let package = Package(
    name: "swift-benchmarks",
    platforms: [.macOS(.v27)],
    products: [.executable(name: "SmoothnessHost", targets: ["SmoothnessHost"])],
    dependencies: [
        .package(path: "../packages/core"),
        .package(path: "../packages/bench-plugin"),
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
    'benches/Benchmarks/CoreBenchmarks/main.swift': 'import Core\nprint(coreValue)\n',
    'benches/Sources/SmoothnessHost/main.swift': 'import Core\nprint(coreValue)\n',
    'benches/Thresholds/6.4/CoreBenchmarks.Basic.p90.json': '{"instructions": 1000, "mallocCountTotal": 0, "throughput": 5000}\n',
} as const;

const StandaloneMetadata = Schema.Struct({ standalone: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stubSwift = (workspace: Workspace, body: string) => {
    const binDir = join(workspace.root, 'fake-bin');
    const scriptPath = join(binDir, 'swift');
    workspace.write({ 'fake-bin/swift': `#!/bin/sh\n${body}\n` });
    chmodSync(scriptPath, 0o755);
    return `${binDir}:${env['PATH'] ?? ''}`;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Swift benchmark package inference and companion configurations', () => {
    it('detects BenchmarkPlugin generically, keeps cross-package edges and standalone check, skips module splitting and install, and derives companion configs', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const node = graph.nodes['swift-benchmarks']?.data;
        const benchTarget = node?.targets?.['bench'];
        const benchInputs = new Set((benchTarget?.inputs ?? []).filter(Predicate.isString));
        const [checkOptions, updateOptions, stacksOptions, smoothnessOptions] = await Promise.all([
            Workspace.targetOptions(bench.options, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'check' }),
            Workspace.targetOptions(bench.options, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'update' }),
            Workspace.targetOptions(bench.options, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'stacks' }),
            Workspace.targetOptions(bench.options, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'smoothness' }),
        ]);

        expect({
            splitModules: ['CoreBenchmarks', 'SmoothnessHost'].filter((name) => name in graph.nodes),
            hasCheck: 'check' in (node?.targets ?? {}),
            hasInstall: 'install' in (node?.targets ?? {}),
            hasPack: 'pack' in (node?.targets ?? {}),
            executor: benchTarget?.executor,
            cache: benchTarget?.cache,
            parallelism: benchTarget?.parallelism,
            standalone: Schema.decodeUnknownSync(StandaloneMetadata)(benchTarget?.metadata).standalone,
            defaultConfiguration: benchTarget?.defaultConfiguration,
            configurationNames: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
            hasThresholdsInput: benchInputs.has('{workspaceRoot}/benches/Thresholds/6.4/**/*'),
            hasCoreSourceInput: benchInputs.has('{workspaceRoot}/packages/core/Sources/Core/**/*'),
            hasCoreEdge: (graph.dependencies['swift-benchmarks'] ?? []).some(({ target, type }) => target === 'Core' && type === 'implicit'),
            checkOptions,
            updateOptions,
            stacksOptions,
            smoothnessOptions,
        }).toStrictEqual({
            splitModules: [],
            hasCheck: true,
            hasInstall: false,
            hasPack: false,
            executor: '@rasm/nx-swift:bench',
            cache: false,
            parallelism: false,
            standalone: true,
            defaultConfiguration: 'check',
            configurationNames: ['check', 'smoothness', 'stacks', 'update'],
            hasThresholdsInput: true,
            hasCoreSourceInput: true,
            hasCoreEdge: true,
            checkOptions: { packagePath: 'benches', mode: 'benchmark', subcommand: 'check', thresholdsPath: 'Thresholds/6.4' },
            updateOptions: { packagePath: 'benches', mode: 'benchmark', subcommand: 'update', thresholdsPath: 'Thresholds/6.4' },
            stacksOptions: { packagePath: 'benches', mode: 'benchmark', subcommand: 'stacks', thresholdsPath: 'Thresholds/6.4' },
            smoothnessOptions: { packagePath: 'benches', mode: 'executable', subcommand: 'check', thresholdsPath: 'Thresholds/6.4', executable: 'SmoothnessHost' },
        });
    });

    it('builds exact release benchmark and executable invocations omitting --package-path and adding --disable-sandbox', () => {
        expect({
            check: bench.benchmarkArgv({ subcommand: 'check', thresholdsPath: 'Thresholds/6.4', target: undefined, words: [] }),
            checkTarget: bench.benchmarkArgv({ subcommand: 'check', thresholdsPath: 'Thresholds/6.4', target: 'MetalBenchmarks', words: ['--filter', 'blur'] }),
            update: bench.benchmarkArgv({ subcommand: 'update', thresholdsPath: 'Thresholds/6.4', target: undefined, words: [] }),
            stacks: bench.benchmarkArgv({ subcommand: 'stacks', thresholdsPath: 'Thresholds/6.4', target: 'EncodingBenchmarks', words: [] }),
        }).toStrictEqual({
            check: ['swift', 'package', '--disable-sandbox', '--force-resolved-versions', 'benchmark', 'thresholds', 'check', '--path', 'Thresholds/6.4'],
            checkTarget: ['swift', 'package', '--disable-sandbox', '--force-resolved-versions', 'benchmark', 'thresholds', 'check', '--path', 'Thresholds/6.4', '--target', 'MetalBenchmarks', '--filter', 'blur'],
            update: ['swift', 'package', '--disable-sandbox', '--force-resolved-versions', '--allow-writing-to-package-directory', 'benchmark', 'thresholds', 'update', '--path', 'Thresholds/6.4'],
            stacks: ['swift', 'package', '--disable-sandbox', '--force-resolved-versions', 'benchmark', '--allocation-stacks', '--target', 'EncodingBenchmarks'],
        });
    });
});

describe('ordo-one/benchmark stderr, stdout, and exit-code classification', () => {
    it('treats exit 1 with benchmarkThresholdImprovement on check as improved and rejects regressions or crashes in stderr or stdout', () => {
        const hardFailures = ['benchmarkThresholdRegression', 'benchmarkCrashed', 'baselineNotFound', 'noPermissions', 'invalidArgument', 'buildFailed', 'benchmarkUnexpectedReturnCode', 'unknownFailure', 'noMatchingTargetsForRegex'] as const;
        const stdoutFailures = [
            'Deviations worse than threshold\nThe baseline is WORSE than the defined thresholds.\n',
            'One or more benchmark suites crashed during runtime.\n',
            'Likely your benchmark crashed, try running the tool in the debugger.\n',
            '2 benchmark job(s) failed during runtime.\n',
            'One or more benchmarks returned an unexpected return code 256\n',
            'Benchmark failed to run due to build error.\n',
            'Could not find any matching absolute thresholds, failing threshold check.\n',
        ] as const;

        expect({
            zeroCheck: bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Exited', code: 0 }, stderr: '' }),
            improvedCheck: bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Exited', code: 1 }, stderr: 'Error: benchmarkThresholdImprovement\n', stdout: 'Deviations better than threshold\n' }),
            mixedStderrImprovementAndRegression: bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Exited', code: 1 }, stderr: 'Error: benchmarkThresholdImprovement\nError: benchmarkThresholdRegression\n' }),
            mixedStderrImprovementAndStdoutFailure: stdoutFailures.map((output) => bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Exited', code: 1 }, stderr: 'Error: benchmarkThresholdImprovement\n', stdout: output })),
            improvedOnUpdate: bench.classifyExit({ subcommand: 'update', reason: { _tag: 'Exited', code: 1 }, stderr: 'Error: benchmarkThresholdImprovement\n' }),
            improvedOnStacks: bench.classifyExit({ subcommand: 'stacks', reason: { _tag: 'Exited', code: 1 }, stderr: 'Error: benchmarkThresholdImprovement\n' }),
            exitTwo: bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Exited', code: 2 }, stderr: 'Error: benchmarkThresholdImprovement\n' }),
            signaled: bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Signaled', signal: 'SIGKILL' }, stderr: 'Error: benchmarkThresholdImprovement\n' }),
            hardFailureResults: hardFailures.map((token) => bench.classifyExit({ subcommand: 'check', reason: { _tag: 'Exited', code: 1 }, stderr: `Error: ${token}\n` })),
        }).toStrictEqual({
            zeroCheck: 'passed',
            improvedCheck: 'improved',
            mixedStderrImprovementAndRegression: 'failed',
            mixedStderrImprovementAndStdoutFailure: stdoutFailures.map(() => 'failed'),
            improvedOnUpdate: 'failed',
            improvedOnStacks: 'failed',
            exitTwo: 'failed',
            signaled: 'failed',
            hardFailureResults: hardFailures.map(() => 'failed'),
        });
    });
});

describe('direction-aware floor-guard threshold ratchet validation', () => {
    it('classifies snake_case, camelCase, and acronym larger-is-better metrics without substring false positives', () => {
        expect({
            larger: ['throughput', 'mem_copy_bw', 'memoryBandwidth', 'peakGFLOPS', 'copyBW', 'avgFps', 'FPSAverage'].map(bench.metricPolarity),
            smaller: ['wallClock', 'cpuTotal', 'instructions', 'mallocCountTotal', 'retainReleaseDelta', 'subwoofer', 'rgbw'].map(bench.metricPolarity),
        }).toStrictEqual({
            larger: ['larger', 'larger', 'larger', 'larger', 'larger', 'larger', 'larger'],
            smaller: ['smaller', 'smaller', 'smaller', 'smaller', 'smaller', 'smaller', 'smaller'],
        });
    });

    it('accepts initial creation, unchanged, tightened, and newly added thresholds across both polarities and RelativeOrRange entries', () => {
        const prior = {
            'Encoding.JSON.p90.json': {
                cpuTotal: 5000,
                instructions: 10_000,
                mallocCountTotal: 4,
                retainReleaseDelta: 0,
                throughput: 2000,
                mem_copy_bw: 300,
                memoryBandwidth: 400,
                wallClock: { base: 1000, tolerancePercentage: 5, min: 900, max: 1050 },
                decimalExact: { base: 100, tolerancePercentage: 14 },
            },
        };
        const updated = {
            'Encoding.JSON.p90.json': {
                cpuTotal: 4800,
                instructions: 10_000,
                mallocCountTotal: 2,
                retainReleaseDelta: 0,
                throughput: 2500,
                mem_copy_bw: 350,
                memoryBandwidth: 420,
                wallClock: { base: 950, tolerancePercentage: 4, min: 850, max: 980 },
                decimalExact: 114,
                objectAllocCount: 1,
            },
            'Metal.Blur.p90.json': { wallClock: 1200 },
        };

        expect({
            fromEmpty: bench.validateRatchet({}, updated),
            tightened: bench.validateRatchet(prior, updated),
        }).toStrictEqual({
            fromEmpty: [],
            tightened: [],
        });
    });

    it('rejects loosened lower-is-better metrics, lowered higher-is-better metrics, dropped bounds, widened tolerances, and deleted files or metrics', () => {
        const prior = {
            'Encoding.JSON.p90.json': {
                instructions: 10_000,
                retainReleaseDelta: 0,
                throughput: 2000,
                mem_copy_bw: 300,
                memoryBandwidth: 400,
                wallClock: { base: 1000, tolerancePercentage: 5 },
                boundedSmaller: { min: 100, max: 500 },
                boundedLargerBandwidth: { min: 200, max: 600 },
                cpuTotal: 4000,
            },
            'Removed.Bench.p90.json': { wallClock: 500 },
        };
        const updated = {
            'Encoding.JSON.p90.json': {
                instructions: 10_500,
                retainReleaseDelta: 1,
                throughput: 1800,
                mem_copy_bw: 250,
                memoryBandwidth: 390,
                wallClock: { base: 900, tolerancePercentage: 10 },
                boundedSmaller: { min: 100 },
                boundedLargerBandwidth: { max: 600 },
            },
        };
        const violations = bench.validateRatchet(prior, updated);

        expect({
            count: violations.length,
            hasInstructions: violations.some((line) => line.includes('instructions') && line.includes('prefers smaller')),
            hasRetainDelta: violations.some((line) => line.includes('retainReleaseDelta') && line.includes('prefers smaller')),
            hasThroughput: violations.some((line) => line.includes('throughput') && line.includes('prefers larger')),
            hasBandwidth: violations.some((line) => line.includes('mem_copy_bw') && line.includes('prefers larger')),
            hasCamelBandwidth: violations.some((line) => line.includes('memoryBandwidth') && line.includes('prefers larger')),
            hasTolerance: violations.some((line) => line.includes('wallClock') && line.includes('tolerancePercentage')),
            hasDroppedUpper: violations.some((line) => line.includes('boundedSmaller') && line.includes('dropped upper bound')),
            hasDroppedLower: violations.some((line) => line.includes('boundedLargerBandwidth') && line.includes('dropped lower bound')),
            hasRemovedMetric: violations.some((line) => line.includes('cpuTotal') && line.includes('removed metric')),
            hasRemovedFile: violations.some((line) => line.includes('Removed.Bench.p90.json') && line.includes('removed threshold baseline file')),
        }).toStrictEqual({
            count: 10,
            hasInstructions: true,
            hasRetainDelta: true,
            hasThroughput: true,
            hasBandwidth: true,
            hasCamelBandwidth: true,
            hasTolerance: true,
            hasDroppedUpper: true,
            hasDroppedLower: true,
            hasRemovedMetric: true,
            hasRemovedFile: true,
        });
    });

    it('merges committed HEAD baselines over hand-loosened disk values while keeping uncommitted new metrics and files', () => {
        const merged = bench.mergeBaselines(
            {
                'Core.p90.json': { instructions: 9999, uncommittedMetric: 5 },
                'Uncommitted.p90.json': { wallClock: 300 },
            },
            {
                'Core.p90.json': { instructions: 1000 },
                'CommittedOnly.p90.json': { cpuTotal: 200 },
            },
        );

        expect(merged).toStrictEqual({
            'Core.p90.json': { instructions: 1000, uncommittedMetric: 5 },
            'Uncommitted.p90.json': { wallClock: 300 },
            'CommittedOnly.p90.json': { cpuTotal: 200 },
        });
    });
});

describe('bench executor runtime behavior', () => {
    it('accepts pure improvement, rejects mixed improvement+regression, rolls back loosened updates including newly created files, and runs companions in package cwd', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const baselinePath = join(workspace.root, 'benches/Thresholds/6.4/CoreBenchmarks.Basic.p90.json');
        const orphanPath = join(workspace.root, 'benches/Thresholds/6.4/CoreBenchmarks.Orphan.p90.json');
        const addedPath = join(workspace.root, 'benches/Thresholds/6.4/CoreBenchmarks.Added.p90.json');
        const originalBaseline = readFileSync(baselinePath, 'utf-8');

        vi.stubEnv('PATH', stubSwift(workspace, 'echo "Deviations better than threshold"\necho "Error: benchmarkThresholdImprovement" >&2\nexit 1'));
        const improved = await workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'check' });
        vi.unstubAllEnvs();

        vi.stubEnv('PATH', stubSwift(workspace, 'echo "Deviations worse than threshold"\necho "Error: benchmarkThresholdImprovement" >&2\nexit 1'));

        await expect(workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'check' })).rejects.toThrow(/exited 1/u);

        vi.unstubAllEnvs();
        vi.stubEnv('PATH', stubSwift(workspace, 'echo "Error: benchmarkThresholdRegression" >&2\nexit 1'));

        await expect(workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'check' })).rejects.toThrow(/benchmarkThresholdRegression/u);

        vi.unstubAllEnvs();
        vi.stubEnv('PATH', stubSwift(workspace, 'printf \'{"instructions": 1500, "mallocCountTotal": 0, "throughput": 5000}\\n\' > Thresholds/6.4/CoreBenchmarks.Basic.p90.json\nprintf \'{"wallClock": 100}\\n\' > Thresholds/6.4/CoreBenchmarks.Orphan.p90.json\nexit 0'));

        await expect(workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'update' })).rejects.toThrow(/floor-guard rejected loosened benchmark thresholds.*instructions.*1000 to 1500/u);

        vi.unstubAllEnvs();
        const afterLoosened = readFileSync(baselinePath, 'utf-8');
        const orphanRemoved = !existsSync(orphanPath);

        vi.stubEnv('PATH', stubSwift(workspace, 'printf \'{"instructions": 900, "mallocCountTotal": 0, "throughput": 5500, "objectAllocCount": 0}\\n\' > Thresholds/6.4/CoreBenchmarks.Basic.p90.json\nprintf \'{"wallClock": 250}\\n\' > Thresholds/6.4/CoreBenchmarks.Added.p90.json\nexit 0'));
        const tightened = await workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'update' });
        vi.unstubAllEnvs();
        const afterTightened = readFileSync(baselinePath, 'utf-8');
        const addedCreated = existsSync(addedPath);

        vi.stubEnv('PATH', stubSwift(workspace, 'printf "%s\\n" "$PWD|$*" > executable-run.txt\nexit 0'));
        const companion = await workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'smoothness' });
        vi.unstubAllEnvs();
        const companionLog = readFileSync(join(workspace.root, 'benches/executable-run.txt'), 'utf-8').trim();

        expect({
            improved: improved.success,
            restoredAfterLoosened: afterLoosened === originalBaseline,
            orphanRemoved,
            tightened: tightened.success,
            updatedAfterTightened: afterTightened.includes('"instructions": 900') && afterTightened.includes('"objectAllocCount": 0'),
            addedCreated,
            companion: companion.success,
            companionRanInPackageCwd: companionLog.endsWith('/benches|run --force-resolved-versions -c release SmoothnessHost'),
        }).toStrictEqual({
            improved: true,
            restoredAfterLoosened: true,
            orphanRemoved: true,
            tightened: true,
            updatedAfterTightened: true,
            addedCreated: true,
            companion: true,
            companionRanInPackageCwd: true,
        });
    });

    it('enforces committed UTF-8 git baselines via ls-tree -z, rejects invalid half-pair thresholds, validates missing executable, and supports dryRun', async ({ workspace }) => {
        const utf8File = 'benches/Thresholds/6.4/MetalBenchmarks.Blur 3840×2160.p90.json';
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write({
                ...BENCHMARK_WORKSPACE,
                [utf8File]: '{"wallClock": 1500}\n',
            })
            .graph(swiftPlugin);
        execFileSync('git', ['init', '--quiet'], { cwd: workspace.root });
        execFileSync('git', ['config', 'user.email', 'bench@example.com'], { cwd: workspace.root });
        execFileSync('git', ['config', 'user.name', 'Bench'], { cwd: workspace.root });
        execFileSync('git', ['add', utf8File], { cwd: workspace.root });
        execFileSync('git', ['commit', '--quiet', '-m', 'seed utf8 baseline'], { cwd: workspace.root });

        workspace.write({ [utf8File]: '{"wallClock": 9999}\n' });
        vi.stubEnv('PATH', stubSwift(workspace, 'printf \'{"wallClock": 2000}\\n\' > "Thresholds/6.4/MetalBenchmarks.Blur 3840×2160.p90.json"\nexit 0'));

        await expect(workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'update' })).rejects.toThrow(/MetalBenchmarks\.Blur 3840×2160\.p90\.json.*1500 to 2000/u);

        vi.unstubAllEnvs();
        workspace.write({ [utf8File]: '{"wallClock": {"base": 1500}}\n' });
        vi.stubEnv('PATH', stubSwift(workspace, 'exit 0'));

        await expect(workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'update' })).rejects.toThrow(/undecodable/u);

        vi.unstubAllEnvs();

        await expect(workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench' }, { mode: 'executable', dryRun: true })).rejects.toThrow(/missing.*executable option/u);

        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const dryRunBenchmark = await workspace.execute(bench, { graph, project: 'swift-benchmarks', target: 'bench', configuration: 'check' }, { dryRun: true });
        const logged = log.mock.calls.map((call) => String(call.at(-1)));
        log.mockRestore();

        expect({
            dryRunBenchmark: dryRunBenchmark.success,
            loggedWouldRun: logged.some((line) => line.startsWith('would run: swift package --disable-sandbox --force-resolved-versions benchmark thresholds check --path Thresholds/6.4')),
        }).toStrictEqual({
            dryRunBenchmark: true,
            loggedWouldRun: true,
        });
    });
});
