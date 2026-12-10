import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixtures } from '#/fixtures';

const { it } = Workspace;
const { configuredGraph, presets } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCH_MAIN = [
    '#include <cstdio>',
    '#include <cstdlib>',
    '#include <cstring>',
    'int main(int argc, char** argv) {',
    '    const char* out = nullptr;',
    '    for (int idx = 1; idx < argc; ++idx) {',
    '        if (std::strncmp(argv[idx], "--benchmark_out=", 16) == 0) { out = argv[idx] + 16; }',
    '    }',
    '    if (out == nullptr) { return 2; }',
    '    const char* raw = std::getenv("FIXTURE_BENCH_TIME_NS");',
    '    const char* fail = std::getenv("FIXTURE_BENCH_ERROR");',
    '    const char* empty = std::getenv("FIXTURE_BENCH_EMPTY");',
    '    const double base = raw != nullptr ? std::atof(raw) : 100.0;',
    '    std::FILE* file = std::fopen(out, "wb");',
    '    if (file == nullptr) { return 3; }',
    String.raw`    std::fprintf(file, "{\"benchmarks\":[");`,
    '    if (fail != nullptr && fail[0] != 0) {',
    String.raw`        std::fprintf(file, "{\"name\":\"BM_Kernel\",\"run_name\":\"BM_Kernel\",\"run_type\":\"iteration\",\"error_occurred\":true,\"error_message\":\"%s\",\"real_time\":0,\"cpu_time\":0,\"time_unit\":\"ns\"}", fail);`,
    '    } else if (empty == nullptr || empty[0] == 0) {',
    '        for (int rep = 0; rep < 10; ++rep) {',
    '            const double sample = base + static_cast<double>(rep % 3) * 0.2;',
    String.raw`            std::fprintf(file, "%s{\"name\":\"BM_Kernel/repeats:10\",\"run_name\":\"BM_Kernel\",\"run_type\":\"iteration\",\"real_time\":%.3f,\"cpu_time\":%.3f,\"time_unit\":\"ns\",\"items_per_second\":%.3f}", rep == 0 ? "" : ",", sample, sample, 1e9 / sample);`,
    '        }',
    '    }',
    String.raw`    std::fprintf(file, "]}\n");`,
    '    std::fclose(file);',
    '    return 0;',
    '}',
].join('\n');

const benchTree = {
    'CMakeLists.txt': ['cmake_minimum_required(VERSION 4.5)', 'project(BenchFixture LANGUAGES CXX)', 'add_library(benchmark::benchmark INTERFACE IMPORTED)', 'add_subdirectory(benches/kernel)', 'add_subdirectory(apps/plain)'].join('\n'),
    'benches/kernel/CMakeLists.txt': ['project(kernel_bench LANGUAGES CXX)', 'add_executable(kernel_bench main.cpp)', 'target_link_libraries(kernel_bench PRIVATE benchmark::benchmark)'].join('\n'),
    'benches/kernel/main.cpp': `${BENCH_MAIN}\n`,
    'apps/plain/CMakeLists.txt': ['project(plain_app LANGUAGES CXX)', 'add_executable(plain_app main.cpp)'].join('\n'),
    'apps/plain/main.cpp': 'int main() { return 0; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeSuite = (name: string, values: readonly number[], options: { readonly metric?: 'cpu_time' | 'items_per_second' | 'total_allocated_bytes' | 'net_heap_growth'; readonly timeUnit?: 'ns' | 'us' | 'ms' } = {}) => ({
    benchmarks: values.map((value, index) => ({
        name: `${name}/repeats:${values.length}#${index}`,
        run_name: name,
        run_type: 'iteration',
        ...(options.metric === undefined || options.metric === 'cpu_time' ? { cpu_time: value, time_unit: options.timeUnit ?? 'ns' } : { [options.metric]: value }),
    })),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('bench inference', () => {
    it('infers bench strictly for Release presets of executable targets linked against imported benchmark::benchmark', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'CMakePresets.json': presets({
                    debug: { CMAKE_BUILD_TYPE: 'Debug' },
                    relwithdebinfo: { CMAKE_BUILD_TYPE: 'RelWithDebInfo' },
                    release: { CMAKE_BUILD_TYPE: 'Release' },
                    'release-alt': { CMAKE_BUILD_TYPE: 'Release' },
                }),
            }),
            { outputPath: '.artifacts/cmake/{projectName}', baselinesPath: 'tests/benchmarks/baselines/cpp' },
        );

        const benchTarget = graph.nodes['kernel_bench']?.data.targets?.['bench'];
        const plainBench = graph.nodes['plain_app']?.data.targets?.['bench'];

        expect({
            plainBench,
            executor: benchTarget?.executor,
            cache: benchTarget?.cache,
            parallelism: benchTarget?.parallelism,
            defaultConfiguration: benchTarget?.defaultConfiguration,
            configurations: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
        }).toStrictEqual({
            plainBench: undefined,
            executor: '@rasm/nx-cpp:bench',
            cache: false,
            parallelism: false,
            defaultConfiguration: 'release',
            configurations: ['release', 'release-alt', 'update'],
        });
        await expect(Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'release' })).resolves.toStrictEqual({
            tree: '.',
            presets: [{ configure: 'release', build: ['--preset', 'release'] }],
            executables: ['build/release/benches/kernel/kernel_bench'],
            outputDir: '.artifacts/cmake/kernel_bench/bench',
            baselinesDir: 'tests/benchmarks/baselines/cpp',
        });
        await expect(Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' })).resolves.toMatchObject({
            executables: ['build/release/benches/kernel/kernel_bench'],
            updateBaseline: true,
        });
    });

    it('omits baselinesDir and falls back to member directory bench folder when options omit outputPath and baselinesPath', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }),
            }),
        );

        await expect(Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench' })).resolves.toMatchObject({
            outputDir: 'build/release/benches/kernel/bench',
            executables: ['build/release/benches/kernel/kernel_bench'],
        });
        expect('baselinesDir' in (graph.nodes['kernel_bench']?.data.targets?.['bench']?.options ?? {})).toBe(false);
    });
});

describe('mann-whitney u-test and floor-guard', () => {
    it('computes exact two-sided p-values for tie-free small samples and tie-corrected asymptotic p-values for tied or large samples', () => {
        const flat = Array.make(10, 10, 10, 10, 10, 10, 10, 10, 10, 10);
        const identical = runBench.mannWhitneyU(flat, flat);
        const exactThree = runBench.mannWhitneyU(Array.make(1, 2, 3), Array.make(4, 5, 6));
        const exactFour = runBench.mannWhitneyU(Array.make(1, 2, 3, 4), Array.make(5, 6, 7, 8));
        const exactTen = runBench.mannWhitneyU(Array.make(1, 2, 3, 4, 5, 6, 7, 8, 9, 10), Array.make(11, 12, 13, 14, 15, 16, 17, 18, 19, 20));
        const exactUnbalanced = runBench.mannWhitneyU(Array.make(1, 2), Array.make(3, ...Array.makeBy(24, (index) => index + 4)));
        const allocShift = runBench.mannWhitneyU(Array.make(0, 0, 0, 0, 0, 0, 0, 0, 0, 0), Array.make(1, 1, 1, 1, 1, 1, 1, 1, 1, 1));
        const noisy = runBench.mannWhitneyU(Array.make(10, 12, 14, 16, 18, 11, 13, 15, 17, 19), Array.make(10.5, 12.5, 14.5, 16.5, 18.5, 11.5, 13.5, 15.5, 17.5, 19.5));
        const largeBase = Array.make(1, ...Array.makeBy(24, (index) => index + 2));
        const largeCand = Array.make(101, ...Array.makeBy(24, (index) => index + 102));
        const largeSeparated = runBench.mannWhitneyU(largeBase, largeCand);

        expect(exactThree.pValue).toBeCloseTo(2 / 20, 12);
        expect(exactFour.pValue).toBeCloseTo(2 / 70, 12);
        expect(exactTen.pValue).toBeCloseTo(2 / 184_756, 12);
        expect(exactUnbalanced.pValue).toBeCloseTo(2 / 351, 12);
        expect({
            identicalP: identical.pValue,
            identicalDelta: identical.deltaRatio,
            allocShiftSignificant: allocShift.pValue < 0.001,
            noisyInsignificant: noisy.pValue > 0.05,
            largeSignificant: largeSeparated.pValue < 1e-6,
        }).toStrictEqual({
            identicalP: 1,
            identicalDelta: 0,
            allocShiftSignificant: true,
            noisyInsignificant: true,
            largeSignificant: true,
        });
    });

    it('enforces direction-aware floor-guard across time, throughput, memory manager counters, tied-median tail regressions, unit normalization, errors, and missing benchmarks', () => {
        const slowerTime = runBench.evaluateSuite({
            baseline: makeSuite('BM_Op', [100, 101, 99, 100, 102, 100, 99, 101, 100, 101]),
            candidate: makeSuite('BM_Op', [140, 142, 139, 141, 140, 143, 141, 140, 142, 141]),
        });
        const fasterTime = runBench.evaluateSuite({
            baseline: makeSuite('BM_Op', [100, 101, 99, 100, 102, 100, 99, 101, 100, 101]),
            candidate: makeSuite('BM_Op', [60, 61, 59, 60, 62, 60, 59, 61, 60, 61]),
        });
        const lowerThroughput = runBench.evaluateSuite({
            baseline: makeSuite('BM_Throughput', [1000, 1010, 995, 1005, 1000, 998, 1002, 1004, 997, 1001], { metric: 'items_per_second' }),
            candidate: makeSuite('BM_Throughput', [700, 710, 695, 705, 700, 698, 702, 704, 697, 701], { metric: 'items_per_second' }),
        });
        const heapLeak = runBench.evaluateSuite({
            baseline: makeSuite('BM_Heap', [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], { metric: 'net_heap_growth' }),
            candidate: makeSuite('BM_Heap', [4096, 4096, 4096, 4096, 4096, 4096, 4096, 4096, 4096, 4096], { metric: 'net_heap_growth' }),
        });
        const tailSpikeTiedMedian = runBench.evaluateSuite({
            baseline: makeSuite('BM_Tail', [10, 10, 10, 10, 10, 10, 10, 10, 10, 10]),
            candidate: makeSuite('BM_Tail', [10, 10, 10, 10, 10, 10, 50, 50, 50, 50]),
        });
        const bimodalStochasticRegression = runBench.evaluateSuite({
            baseline: makeSuite('BM_Bimodal', [...Array.replicate(1, 9), ...Array.replicate(10, 11)]),
            candidate: makeSuite('BM_Bimodal', [...Array.replicate(9, 11), ...Array.replicate(100, 9)]),
        });
        const droppedMetric = runBench.evaluateSuite({
            baseline: {
                benchmarks: Array.makeBy(10, (index) => ({ name: `BM_Metric#${index}`, run_name: 'BM_Metric', run_type: 'iteration', cpu_time: 100, time_unit: 'ns' as const, net_heap_growth: 0 })),
            },
            candidate: makeSuite('BM_Metric', Array.replicate(100, 10)),
        });
        const crossUnitEqual = runBench.evaluateSuite({
            baseline: makeSuite('BM_Unit', [1, 1.01, 0.99, 1, 1.02, 1, 0.99, 1.01, 1, 1.01], { timeUnit: 'us' }),
            candidate: makeSuite('BM_Unit', [1000, 1010, 990, 1000, 1020, 1000, 990, 1010, 1000, 1010], { timeUnit: 'ns' }),
        });
        const droppedBenchmark = runBench.evaluateSuite({
            baseline: makeSuite('BM_Required', [10, 10, 10, 10, 10, 10, 10, 10, 10, 10]),
            candidate: makeSuite('BM_Other', [10, 10, 10, 10, 10, 10, 10, 10, 10, 10]),
        });
        const erroredBenchmark = runBench.evaluateSuite({
            baseline: makeSuite('BM_Fail', [100, 101, 99, 100, 102, 100, 99, 101, 100, 101]),
            candidate: {
                benchmarks: [{ name: 'BM_Fail', run_name: 'BM_Fail', run_type: 'iteration', error_occurred: true, error_message: 'Metal device unavailable', cpu_time: 0, time_unit: 'ns' }],
            },
        });
        const skippedBenchmark = runBench.evaluateSuite({
            baseline: makeSuite('BM_Skip', [100, 101, 99, 100, 102, 100, 99, 101, 100, 101]),
            candidate: {
                benchmarks: [{ name: 'BM_Skip', run_name: 'BM_Skip', run_type: 'iteration', skipped: true, skip_message: 'precondition unmet', cpu_time: 0, time_unit: 'ns' }],
            },
        });
        const ignoresAggregates = runBench.evaluateSuite({
            baseline: {
                benchmarks: [...makeSuite('BM_Agg', [50, 51, 49, 50, 52, 50, 49, 51, 50, 51]).benchmarks, { name: 'BM_Agg_mean', run_name: 'BM_Agg', run_type: 'aggregate', cpu_time: 1, time_unit: 'ns' }],
            },
            candidate: {
                benchmarks: [...makeSuite('BM_Agg', [50, 51, 49, 50, 52, 50, 49, 51, 50, 51]).benchmarks, { name: 'BM_Agg_mean', run_name: 'BM_Agg', run_type: 'aggregate', cpu_time: 9999, time_unit: 'ns' }],
            },
        });

        expect({
            slowerTimePassed: slowerTime.passed,
            slowerStatus: slowerTime.comparisons[0]?.status,
            fasterTimePassed: fasterTime.passed,
            fasterStatus: fasterTime.comparisons[0]?.status,
            lowerThroughputPassed: lowerThroughput.passed,
            heapLeakPassed: heapLeak.passed,
            heapLeakStatus: heapLeak.comparisons[0]?.status,
            tailSpikePassed: tailSpikeTiedMedian.passed,
            tailSpikeStatus: tailSpikeTiedMedian.comparisons[0]?.status,
            bimodalPassed: bimodalStochasticRegression.passed,
            bimodalStatus: bimodalStochasticRegression.comparisons[0]?.status,
            droppedMetricPassed: droppedMetric.passed,
            droppedMetricMissing: droppedMetric.missing,
            crossUnitPassed: crossUnitEqual.passed,
            crossUnitStatus: crossUnitEqual.comparisons[0]?.status,
            droppedPassed: droppedBenchmark.passed,
            droppedMissing: droppedBenchmark.missing,
            droppedAdded: droppedBenchmark.added,
            erroredPassed: erroredBenchmark.passed,
            erroredCount: erroredBenchmark.errored.length,
            skippedPassed: skippedBenchmark.passed,
            skippedCount: skippedBenchmark.errored.length,
            ignoresAggregatesPassed: ignoresAggregates.passed,
            ignoresAggregatesStatus: ignoresAggregates.comparisons[0]?.status,
        }).toStrictEqual({
            slowerTimePassed: false,
            slowerStatus: 'regressed',
            fasterTimePassed: true,
            fasterStatus: 'improved',
            lowerThroughputPassed: false,
            heapLeakPassed: false,
            heapLeakStatus: 'regressed',
            tailSpikePassed: false,
            tailSpikeStatus: 'regressed',
            bimodalPassed: false,
            bimodalStatus: 'regressed',
            droppedMetricPassed: false,
            droppedMetricMissing: ['BM_Metric [net_heap_growth]'],
            crossUnitPassed: true,
            crossUnitStatus: 'unchanged',
            droppedPassed: false,
            droppedMissing: ['BM_Required'],
            droppedAdded: ['BM_Other'],
            erroredPassed: false,
            erroredCount: 1,
            skippedPassed: false,
            skippedCount: 1,
            ignoresAggregatesPassed: true,
            ignoresAggregatesStatus: 'unchanged',
        });
    });
});

describe('bench executor', () => {
    it('creates baseline on first update, passes unchanged or faster runs, and rejects regressed runs even on update', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }),
            }),
            { baselinesPath: 'baselines/cpp' },
        );
        const baselinePath = join(workspace.root, 'baselines/cpp/kernel_bench.json');

        await expect(workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' })).rejects.toSatisfy(refused(/baseline not found/u));

        const created = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' });
        const recorded = readFileSync(baselinePath, 'utf-8');

        const unchanged = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' });

        vi.stubEnv('FIXTURE_BENCH_TIME_NS', '180');
        const regressedCheck = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        const regressedUpdate = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        expect([created.success, existsSync(baselinePath), unchanged.success, refused(/floor-guard rejected benchmark run/u)(regressedCheck), refused(/floor-guard rejected benchmark run/u)(regressedUpdate), readFileSync(baselinePath, 'utf-8') === recorded]).toStrictEqual([true, true, true, true, true, true]);
    });

    it('skips baseline comparison when baselinesDir is unset and rejects errored or empty benchmark suites', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }),
            }),
        );

        const result = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' });

        vi.stubEnv('FIXTURE_BENCH_ERROR', 'synthetic kernel failure');
        const errored = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        vi.stubEnv('FIXTURE_BENCH_EMPTY', '1');
        const empty = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        expect([result.success, existsSync(join(workspace.root, 'build/release/benches/kernel/bench/kernel_bench.json')), refused(/benchmark reported execution errors/u)(errored), refused(/benchmark produced no iteration entries/u)(empty)]).toStrictEqual([true, true, true, true]);
    });
});
