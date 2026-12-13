import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { Suite } from '@rasm/nx/benchmark/suite';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Predicate, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixture } from '#/fixtures';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGE = 'tests/benchmarks/swift';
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
    it('detects BenchmarkPlugin generically, splits each executable target into its own bench project with cross-package edges and a host tag, keeps the package check, skips install, and derives committed gate paths', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const packaged = graph.nodes['swift-benchmarks']?.data;
        const suite = graph.nodes['CoreBenchmarks']?.data;
        const benchTarget = suite?.targets?.['bench'];
        const benchInputs = new Set((benchTarget?.inputs ?? []).filter(Predicate.isString));
        const options = (project: string, configuration?: string) => Workspace.targetOptions(bench.options, { graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const [gated, update, smoke, stacks, smoothness] = await Promise.all([options('CoreBenchmarks'), options('CoreBenchmarks', 'update'), options('CoreBenchmarks', 'smoke'), options('CoreBenchmarks', 'stacks'), options('SmoothnessHost')]);

        expect({
            suites: ['CoreBenchmarks', 'SmoothnessHost'].filter((name) => name in graph.nodes),
            packageTargets: ['check', 'install', 'pack', 'bench'].filter((name) => name in (packaged?.targets ?? {})),
            suiteRoot: suite?.root,
            tags: suite?.tags,
            host: suite?.metadata?.['host'],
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
            packageTargets: ['check'],
            suiteRoot: `${PACKAGE}/Benchmarks/CoreBenchmarks`,
            tags: ['bench:headless'],
            host: undefined,
            executor: '@rasm/nx-swift:bench',
            cache: false,
            parallelism: false,
            configurationNames: ['smoke', 'stacks', 'update'],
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

    it('plans histogram sample, smoke, allocation stack, and companion invocations over the workspace scratch build folder under dryRun', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const task = (configuration?: string, project = 'CoreBenchmarks') => ({ graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        await workspace.execute(bench, task(), { dryRun: true, outputDir: '.artifacts/swift/CoreBenchmarks' });
        await workspace.execute(bench, task(), { dryRun: true, outputDir: '.artifacts/swift/CoreBenchmarks', target: 'MetalBenchmarks' });
        await workspace.execute(bench, task('smoke'), { dryRun: true, __unparsed__: ['--filter', 'blur'] });
        await workspace.execute(bench, task('stacks'), { dryRun: true, target: 'EncodingBenchmarks' });
        await workspace.execute(bench, task(undefined, 'SmoothnessHost'), { dryRun: true });
        const planned = log.mock.calls
            .map((call) => String(call.at(-1)))
            .filter((line) => line.startsWith('would run: '))
            .map((line) => line.replace(/--scratch-path \S+\/tests\/benchmarks\/swift\/\.build /u, '--scratch-path <scratch> '));
        log.mockRestore();
        const samples = join(workspace.root, '.artifacts/swift/CoreBenchmarks/samples');

        expect(planned).toStrictEqual([
            `would run: swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark --format histogramSamples --path ${samples} --time-units nanoseconds --no-progress --quiet --target CoreBenchmarks`,
            `would run: swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark --format histogramSamples --path ${samples} --time-units nanoseconds --no-progress --quiet --target MetalBenchmarks`,
            'would run: swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark --target CoreBenchmarks --filter blur',
            'would run: swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark --allocation-stacks --target EncodingBenchmarks',
            'would run: swift run --scratch-path <scratch> --force-resolved-versions -c release SmoothnessHost',
        ]);
    });
});

describe('@rasm/nx-swift:bench executor', () => {
    it('decodes histogram sample exports into one Suite per target, records the first gated run, gates with git ratchet and ledger rows, refuses partial and undecodable runs, and runs companions in the package folder', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const task = (configuration?: string, project = 'CoreBenchmarks') => ({ graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const argsLog = join(workspace.root, 'swift-args.log');
        Workspace.prependPath(join(workspace.root, '.bin'), {
            swift: [
                `printf '%s|%s\\n' "$PWD" "$*" >> "${argsLog}"`,
                'out=""',
                'while [ $# -gt 0 ]; do case "$1" in --path) out="$2"; shift 2 ;; *) shift ;; esac; done',
                '[ -z "$out" ] && exit 0',
                'mkdir -p "$out"',
                'wall="${FIXTURE_WALL_NS:-1000}"',
                `{ printf '%s\\n' "\${FIXTURE_WALL_HEADER:-Time (wall clock) (ns)}"; seq "$wall" "$((wall + 19))"; } > "$out/Current_run.CoreBenchmarks.Basic_n=16.wallClock.histogram.samples.tsv"`,
                `{ printf 'Malloc (total) \\n'; seq 1 20 | sed "s/.*/\${FIXTURE_MALLOCS:-0}/"; } > "$out/Current_run.CoreBenchmarks.Basic_n=16.mallocCountTotal.histogram.samples.tsv"`,
                `{ printf 'Instructions (K)\\n'; seq 10 29; } > "$out/Current_run.CoreBenchmarks.Basic_n=16.instructions.histogram.samples.tsv"`,
            ].join('\n'),
        });
        const baselinePath = Suite.resolvePath({ directory: join(workspace.root, 'tests/benchmarks/baselines'), ecosystem: 'swift', suite: 'CoreBenchmarks', platform, arch });

        const smoke = await workspace.execute(bench, task('smoke'));
        const ungated = existsSync(baselinePath);
        const created = await workspace.execute(bench, task());
        const updated = await workspace.execute(bench, task('update'));
        workspace.committed();
        const recorded = readFileSync(baselinePath, 'utf-8');
        const steady = await workspace.execute(bench, task());

        vi.stubEnv('FIXTURE_WALL_NS', '1400');
        const slowCheck = await workspace.execute(bench, task()).catch((error: unknown) => error);
        const slowUpdate = await workspace.execute(bench, task('update')).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_WALL_NS', '1000');

        vi.stubEnv('FIXTURE_MALLOCS', '1');
        const leakCheck = await workspace.execute(bench, task()).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_MALLOCS', '0');

        vi.stubEnv('FIXTURE_WALL_HEADER', 'Time (wall clock) (furlongs)');
        const undecodable = await workspace.execute(bench, task()).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_WALL_HEADER', 'Time (wall clock) (ns)');

        const filteredUpdate = await workspace.execute(bench, task('update'), { __unparsed__: ['--filter', 'Basic'] }).catch((error: unknown) => error);
        const missingExecutable = await workspace.execute(bench, task(), { mode: 'executable' }).catch((error: unknown) => error);
        const companion = await workspace.execute(bench, task(undefined, 'SmoothnessHost'));
        vi.unstubAllEnvs();

        const stored = await Effect.runPromise(Suite.decode(recorded, baselinePath));
        const ledger = readFileSync(join(workspace.root, 'tests/benchmarks/ledger/decision.tsv'), 'utf-8');

        expect({
            smoke: smoke.success,
            ungated,
            created: created.success,
            updated: updated.success,
            steady: steady.success,
            metrics: Record.map(stored.benchmarks.find(({ name }) => name === 'Basic_n=16')?.metrics ?? {}, ({ samples, unit, polarity, budget }) => ({ first: samples[0], unit, polarity, budget })),
            slowCheck: refused(/floor-guard rejected benchmark run/u)(slowCheck),
            slowUpdate: refused(/floor-guard rejected loosened benchmark baseline/u)(slowUpdate),
            leakCheck: refused(/zero-tolerance/u)(leakCheck),
            undecodable: refused(/undecodable/u)(undecodable),
            filteredUpdate: refused(/not a partial one/u)(filteredUpdate),
            missingExecutable: refused(/executable option/u)(missingExecutable),
            companion: companion.success,
            companionRanInPackage: readFileSync(argsLog, 'utf-8')
                .trim()
                .split('\n')
                .at(-1)
                ?.replace(/--scratch-path \S+ /u, '--scratch-path <scratch> ')
                .endsWith(`/${PACKAGE}|run --scratch-path <scratch> --force-resolved-versions -c release SmoothnessHost`),
            ledgerRecordedRejection: ledger.includes('revert\tswift\tmedian-regression') && ledger.includes('revert\tswift\tzero-tolerance'),
            baselineUntouched: readFileSync(baselinePath, 'utf-8') === recorded,
        }).toStrictEqual({
            smoke: true,
            ungated: false,
            created: true,
            updated: true,
            steady: true,
            metrics: {
                wallClock: { first: 1000, unit: 'ns', polarity: 'lower', budget: 'latency' },
                mallocCountTotal: { first: 0, unit: undefined, polarity: 'lower', budget: 'zero-tolerance' },
                instructions: { first: 10_000, unit: undefined, polarity: 'lower', budget: 'instructions' },
            },
            slowCheck: true,
            slowUpdate: true,
            leakCheck: true,
            undecodable: true,
            filteredUpdate: true,
            missingExecutable: true,
            companion: true,
            companionRanInPackage: true,
            ledgerRecordedRejection: true,
            baselineUntouched: true,
        });
    });
});
