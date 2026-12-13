import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import swiftPlugin from '@rasm/nx-swift';
import { bench } from '@rasm/nx-swift/executors/bench/executor';
import { run } from '@rasm/nx-swift/executors/run/executor';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxWorkspace } from '@rasm/nx/workspace';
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
    it('detects BenchmarkPlugin generically, splits each executable target into its own bench project with release build and counted check targets, cross-package edges, and a host tag, keeps the package check, skips install, and derives committed gate paths', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const packaged = graph.nodes['swift-benchmarks']?.data;
        const suite = graph.nodes['CoreBenchmarks']?.data;
        const benchTarget = suite?.targets?.['bench'];
        const benchInputs = new Set((benchTarget?.inputs ?? []).filter(Predicate.isString));
        const options = (project: string, configuration?: string) => Workspace.targetOptions(bench.options, { graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const [build, check, gated, update, smoke, stacks, smoothness] = await Promise.all([
            Workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'build' }),
            Workspace.targetOptions(run.options, { graph, project: 'CoreBenchmarks', target: 'check' }),
            options('CoreBenchmarks'),
            options('CoreBenchmarks', 'update'),
            options('CoreBenchmarks', 'smoke'),
            options('CoreBenchmarks', 'stacks'),
            options('SmoothnessHost'),
        ]);
        const buildArgs = new Set(build.runs.flat());
        const checkArgs = new Set(check.runs.flat());
        const host: unknown = suite?.metadata?.['host'];

        expect({
            suites: ['CoreBenchmarks', 'SmoothnessHost'].filter((name) => name in graph.nodes),
            packageTargets: ['check', 'install', 'pack', 'bench'].filter((name) => name in (packaged?.targets ?? {})),
            suiteTargets: Record.keys(suite?.targets ?? {}).toSorted(),
            companionTargets: Record.keys(graph.nodes['SmoothnessHost']?.data.targets ?? {}).toSorted(),
            releaseBuild: ['--configuration', 'release', '--product', 'CoreBenchmarks'].every((flag) => buildArgs.has(flag)) && !buildArgs.has('--traits'),
            countedCheck: ['--traits', 'AllocationCounting', '--product', 'CoreBenchmarks'].every((flag) => checkArgs.has(flag)) && checkArgs.values().some((flag) => flag.endsWith('.build-AllocationCounting')),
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
            packageTargets: ['check'],
            suiteTargets: ['bench', 'build', 'check'],
            companionTargets: ['bench', 'build'],
            releaseBuild: true,
            countedCheck: true,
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

    it('plans instructions, counted, and timed rounds into separate folders, smoke, allocation stack, and companion invocations over per-trait scratch folders under dryRun', async ({ workspace }) => {
        const graph = await workspace
            .install(...Fixture.INSTALLED)
            .write(BENCHMARK_WORKSPACE)
            .graph(swiftPlugin);
        const task = (configuration?: string, project = 'CoreBenchmarks') => ({ graph, project, target: 'bench', ...(configuration !== undefined && { configuration }) });
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        const samples = join(workspace.root, '.artifacts/swift/CoreBenchmarks/samples');
        await workspace.execute(bench, task(), { dryRun: true, outputDir: '.artifacts/swift/CoreBenchmarks', rounds: 2 });
        await workspace.execute(bench, task('smoke'), { dryRun: true, __unparsed__: ['--filter', 'blur'] });
        await workspace.execute(bench, task('stacks'), { dryRun: true, target: 'EncodingBenchmarks' });
        await workspace.execute(bench, task(undefined, 'SmoothnessHost'), { dryRun: true });
        const planned = log.mock.calls
            .map((call) => String(call.at(-1)))
            .filter((line) => line.startsWith('would run: '))
            .map((line) =>
                line
                    .replace(/--scratch-path \S+\/tests\/benchmarks\/swift\/\.build(?<trait>\S*) /u, '--scratch-path <scratch>$<trait> ')
                    .replaceAll(samples, '<samples>')
                    .replace(/--path \/\S+/u, '--path <temporary>'),
            );
        log.mockRestore();
        const exported = '--format histogramSamples --time-units nanoseconds --no-progress --quiet';

        expect(planned).toStrictEqual([
            `would run: BENCHMARK_MODE=instructions swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark ${exported} --path <samples>/instructions --target CoreBenchmarks`,
            `would run: BENCHMARK_MODE=counted swift package --traits AllocationCounting --disable-sandbox --scratch-path <scratch>-AllocationCounting --force-resolved-versions benchmark ${exported} --path <samples>/counted --target CoreBenchmarks`,
            `would run: BENCHMARK_MODE=timed swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark ${exported} --path <samples>/timed-1 --target CoreBenchmarks`,
            `would run: BENCHMARK_MODE=timed swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark ${exported} --path <samples>/timed-2 --target CoreBenchmarks`,
            `would run: BENCHMARK_MODE=smoke swift package --disable-sandbox --scratch-path <scratch> --force-resolved-versions benchmark ${exported} --path <temporary> --target CoreBenchmarks --filter blur`,
            'would run: BENCHMARK_MODE=counted swift package --traits AllocationCounting --disable-sandbox --scratch-path <scratch>-AllocationCounting --force-resolved-versions benchmark --allocation-stacks --target EncodingBenchmarks',
            'would run: swift run --scratch-path <scratch> --force-resolved-versions -c release SmoothnessHost',
        ]);
    });
});

describe('@rasm/nx-swift:bench executor', () => {
    it(
        'merges instructions, counted, and timed round exports into one Suite per target, drops throughput, decodes _ns custom metrics as time, records the first gated run, gates with git ratchet and ledger rows, refuses partial, scaled, host-refused, and failed runs, and runs companions in the package folder',
        { timeout: 120_000 },
        async ({ workspace }) => {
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
                    'run="$out/Current_run.CoreBenchmarks.Basic_n=16"',
                    'wall="${FIXTURE_WALL_NS:-1000}"',
                    'case "$BENCHMARK_MODE" in',
                    `timed) [ -n "\${FIXTURE_REFUSAL:-}" ] && { printf 'refused: %s\\n' "$FIXTURE_REFUSAL" >&2; exit 3; }`,
                    `    [ -n "\${FIXTURE_FAILED:-}" ] && printf 'The following benchmarks failed: \\n\\nCoreBenchmarks/%s\\nWriting to %s\\n' "$FIXTURE_FAILED" "$out"`,
                    `    { printf 'Time (wall clock) (ns)\\n'; seq "$wall" "$((wall + 19))"; } > "$run.wallClock.histogram.samples.tsv"`,
                    `    { printf 'Throughput (# / s) (#)\\n'; seq 1 20; } > "$run.throughput.histogram.samples.tsv"`,
                    `    { printf 'gpu_ns \\n'; seq 500 519; } > "$run.gpu_ns.histogram.samples.tsv" ;;`,
                    `smoke) { printf 'Time (wall clock) (ns)\\n'; printf '%s\\n' "$wall"; } > "$run.wallClock.histogram.samples.tsv" ;;`,
                    `counted) { printf '%s\\n' "\${FIXTURE_MALLOC_HEADER:-Malloc (total) }"; seq 1 20 | sed "s/.*/\${FIXTURE_MALLOCS:-0}/"; } > "$run.mallocCountTotal.histogram.samples.tsv" ;;`,
                    `instructions) { printf 'Instructions \\n'; seq 10000 10019; } > "$run.instructions.histogram.samples.tsv" ;;`,
                    'esac',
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

            vi.stubEnv('FIXTURE_MALLOC_HEADER', 'Malloc (total) (K)');
            const scaled = await workspace.execute(bench, task()).catch((error: unknown) => error);
            vi.stubEnv('FIXTURE_MALLOC_HEADER', 'Malloc (total) ');

            vi.stubEnv('FIXTURE_REFUSAL', 'host busy: thermal state 2, low power false');
            const hostRefused = await workspace.execute(bench, task()).catch((error: unknown) => error);
            vi.stubEnv('FIXTURE_REFUSAL', '');

            vi.stubEnv('FIXTURE_FAILED', 'Flaky (n: 4)');
            const failedRun = await workspace.execute(bench, task()).catch((error: unknown) => error);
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
                created: created.success,
                updated: updated.success,
                steady: steady.success,
                metrics: Record.map(stored.benchmarks.find(({ name }) => name === 'Basic_n=16')?.metrics ?? {}, ({ samples, rounds, unit, polarity, budget }) => ({ first: samples[0], rounds: rounds?.length, unit, polarity, budget })),
                slowCheck: refused(/floor-guard rejected benchmark run/u)(slowCheck),
                slowUpdate: refused(/floor-guard rejected loosened benchmark baseline/u)(slowUpdate),
                leakCheck: refused(/zero-tolerance/u)(leakCheck),
                scaled: refused(/undecodable/u)(scaled),
                hostRefused: refused(/refused by its host.*host busy/u)(hostRefused),
                failedRun: refused(/Flaky_\(n:_4\).*failed in timed-1 run/u)(failedRun),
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
                    instructions: { first: 10_000, rounds: undefined, unit: undefined, polarity: 'lower', budget: 'instructions' },
                    mallocCountTotal: { first: 0, rounds: undefined, unit: undefined, polarity: 'lower', budget: 'zero-tolerance' },
                    gpu_ns: { first: 500, rounds: 5, unit: 'ns', polarity: 'lower', budget: 'latency' },
                    wallClock: { first: 1000, rounds: 5, unit: 'ns', polarity: 'lower', budget: 'latency' },
                },
                slowCheck: true,
                slowUpdate: true,
                leakCheck: true,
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
        },
    );
});
