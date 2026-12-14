import { existsSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { Report } from '@rasm/nx-cpp/executors/bench/report';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Order, Record, Schema } from 'effect';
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
    '    bool dry_run = false;',
    '    int repetitions = 10;',
    '    for (int idx = 1; idx < argc; ++idx) {',
    '        if (std::strncmp(argv[idx], "--benchmark_out=", 16) == 0) { out = argv[idx] + 16; }',
    '        if (std::strcmp(argv[idx], "--benchmark_dry_run=true") == 0) { dry_run = true; }',
    '        if (std::strncmp(argv[idx], "--benchmark_repetitions=", 24) == 0) { repetitions = std::atoi(argv[idx] + 24); }',
    '    }',
    '    if (out == nullptr) { return 2; }',
    '    const char* raw = std::getenv("FIXTURE_BENCH_TIME_NS");',
    '    const char* allocs = std::getenv("FIXTURE_BENCH_ALLOCS");',
    '    const char* instr = std::getenv("FIXTURE_BENCH_INSTRUCTIONS");',
    '    const char* fail = std::getenv("FIXTURE_BENCH_ERROR");',
    '    const char* empty = std::getenv("FIXTURE_BENCH_EMPTY");',
    '    const double base = raw != nullptr ? std::atof(raw) : 1000.0;',
    '    const double alloc_val = allocs != nullptr ? std::atof(allocs) : 0.0;',
    '    const double instr_val = instr != nullptr ? std::atof(instr) : 10000.0;',
    '    const int reps = dry_run ? 1 : repetitions;',
    '    std::FILE* file = std::fopen(out, "wb");',
    '    if (file == nullptr) { return 3; }',
    String.raw`    std::fprintf(file, "%s", R"({"context":{"metrics/measurement":"{\"alloc_count\":{\"budget\":\"zero-tolerance\"},\"instructions\":{\"budget\":\"instructions\"}}"},"benchmarks":[)");`,
    '    if (fail != nullptr && fail[0] != 0) {',
    String.raw`        std::fprintf(file, "{\"name\":\"BM_Kernel\",\"run_name\":\"BM_Kernel\",\"run_type\":\"iteration\",\"error_occurred\":true,\"error_message\":\"%s\",\"real_time\":0,\"cpu_time\":0,\"time_unit\":\"ns\"}", fail);`,
    '    } else if (empty == nullptr || empty[0] == 0) {',
    '        for (int rep = 0; rep < reps; ++rep) {',
    '            const double sample = base + static_cast<double>(rep % 3) * 0.5;',
    String.raw`            std::fprintf(file, "%s{\"name\":\"BM_Kernel/repeats:%d\",\"run_name\":\"BM_Kernel\",\"run_type\":\"iteration\",\"real_time\":%.3f,\"cpu_time\":%.3f,\"time_unit\":\"ns\",\"items_per_second\":%.3f,\"alloc_count\":%.3f,\"instructions\":%.3f}", rep == 0 ? "" : ",", reps, sample, sample, 1e9 / sample, alloc_val, instr_val);`,
    '        }',
    '    }',
    String.raw`    std::fprintf(file, "]}\n");`,
    '    std::fclose(file);',
    '    return 0;',
    '}',
].join('\n');

const benchTree = {
    '.gitignore': 'build/\n',
    'CMakeLists.txt': ['cmake_minimum_required(VERSION 4.5)', 'project(BenchFixture LANGUAGES CXX)', 'add_library(benchmark::benchmark INTERFACE IMPORTED)', 'add_subdirectory(benches/kernel)', 'add_subdirectory(apps/plain)'].join('\n'),
    'benches/kernel/CMakeLists.txt': ['project(kernel_bench LANGUAGES CXX)', 'add_library(kernel_support INTERFACE)', 'target_link_libraries(kernel_support INTERFACE benchmark::benchmark)', 'add_executable(kernel_bench main.cpp)', 'target_link_libraries(kernel_bench PRIVATE kernel_support)'].join('\n'),
    'benches/kernel/main.cpp': `${BENCH_MAIN}\n`,
    'apps/plain/CMakeLists.txt': ['project(plain_app LANGUAGES CXX)', 'add_executable(plain_app main.cpp)'].join('\n'),
    'apps/plain/main.cpp': 'int main() { return 0; }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            { outputPath: '.artifacts/cmake/{projectName}', baselinesPath: 'tests/benchmarks/baselines', ledgerPath: 'tests/benchmarks/ledger/decision.tsv' },
        );

        const benchTarget = graph.nodes['kernel_bench']?.data.targets?.['bench'];
        const plainBench = graph.nodes['plain_app']?.data.targets?.['bench'];
        const host: unknown = graph.nodes['kernel_bench']?.data.metadata?.['host'];

        expect({
            plainBench,
            tags: graph.nodes['kernel_bench']?.data.tags,
            host,
            executor: benchTarget?.executor,
            cache: benchTarget?.cache,
            parallelism: benchTarget?.parallelism,
            defaultConfiguration: benchTarget?.defaultConfiguration,
            configurations: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
        }).toStrictEqual({
            plainBench: undefined,
            tags: [],
            host: undefined,
            executor: '@rasm/nx-cpp:bench',
            cache: undefined,
            parallelism: false,
            defaultConfiguration: 'release',
            configurations: ['paired', 'release', 'release-alt', 'smoke', 'update', 'update-force'],
        });

        const release = await Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'release' });

        await expect(Schema.decodePromise(runBench.options)(release)).resolves.toStrictEqual({
            tree: '.',
            presets: [{ configure: 'release', build: ['--preset', 'release'] }],
            executables: ['build/release/benches/kernel/kernel_bench'],
            outputDir: '.artifacts/cmake/kernel_bench/bench',
            baselinesDir: 'tests/benchmarks/baselines',
            ledgerPath: 'tests/benchmarks/ledger/decision.tsv',
            paired: false,
            baseRef: 'origin/main',
            minTime: 0.1,
            minWarmupTime: 0.05,
            alpha: 0.05,
            minDeltaRatio: 0.05,
            instructionMinDeltaRatio: 0.01,
            noiseFloorNs: 0,
            allocTolerance: 0.01,
            allocToleranceBytes: 64,
            updateBaseline: false,
            forceBaselineReset: false,
            smoke: false,
        });
        await expect(Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' })).resolves.toMatchObject({
            executables: ['build/release/benches/kernel/kernel_bench'],
            updateBaseline: true,
        });
        await expect(Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'smoke' })).resolves.toMatchObject({ smoke: true });
    });

    it('records benchmark host metadata from linked host packages without unapproved tags', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'benches/kernel/CMakeLists.txt': [
                    'project(kernel_bench LANGUAGES CXX)',
                    'add_library(rhino_sdk_cpp::OpenNURBS INTERFACE IMPORTED)',
                    'add_library(kernel_support INTERFACE)',
                    'target_link_libraries(kernel_support INTERFACE benchmark::benchmark rhino_sdk_cpp::OpenNURBS)',
                    'add_executable(kernel_bench main.cpp)',
                    'target_link_libraries(kernel_bench PRIVATE kernel_support)',
                ].join('\n'),
                'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }),
            }),
            { hostPackages: { rhino_sdk_cpp: 'rhino' } },
        );

        expect([graph.nodes['kernel_bench']?.data.tags, graph.nodes['kernel_bench']?.data.metadata?.['host']]).toStrictEqual([[], 'rhino']);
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

describe('google benchmark decoder', () => {
    it('decodes time units, PMU counters, zero-tolerance allocs, GPU time, errors, skips, and drops aggregates into canonical Suite', async () => {
        const raw = Formatter.formatJson({
            context: {
                date: '2026-12-10T00:00:00Z',
                num_cpus: 16,
                'metrics/measurement': Formatter.formatJson({ p_core_ratio: { polarity: 'higher', sampling: 'context' }, instructions: { budget: 'instructions' }, alloc_count: { budget: 'zero-tolerance' } }),
                'metrics/gpu': Formatter.formatJson({ '*_ms': { unit: 'ms' }, mpix_per_sec: { unit: 'MPix/s' } }),
            },
            benchmarks: [
                { name: 'BM_Op/repeats:2', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1.5, real_time: 2, time_unit: 'us', alloc_count: 0, instructions: 4200, p_core_ratio: 0.99, gpu_execute_ms: 0.4, kernel_submit_ms: 0.1, mpix_per_sec: 20 },
                { name: 'BM_Op/repeats:2', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1600, real_time: 2100, time_unit: 'ns', alloc_count: 0, instructions: 4210, p_core_ratio: 1, gpu_execute_ms: 0.42, kernel_submit_ms: 0.12, mpix_per_sec: 22 },
                { name: 'BM_Op_mean', run_name: 'BM_Op', run_type: 'aggregate', cpu_time: 999, time_unit: 'us' },
                { name: 'BM_Err', run_name: 'BM_Err', run_type: 'iteration', error_occurred: true, error_message: 'OOM' },
                { name: 'BM_Skip', run_name: 'BM_Skip', run_type: 'iteration', skipped: true, skip_message: 'unsupported' },
                { name: 'BM_Incomplete', run_type: 'iteration', cpu_time: 100, alloc_count: 0 },
                { name: 'BM_Incomplete', run_type: 'iteration', cpu_time: 101 },
            ],
        });

        const { suite } = await Effect.runPromise(Report.decode(raw, 'kernel_bench', 'out.json'));

        expect({
            ecosystem: suite.ecosystem,
            host: suite.host,
            opMetrics: suite.benchmarks[0]?.metrics,
            errored: suite.erroredEntries(),
        }).toStrictEqual({
            ecosystem: 'cpp',
            host: { platform, arch, pCoreRatio: 0.99, capturedAt: '2026-12-10T00:00:00Z', cpuCores: 16 },
            opMetrics: {
                cpu_ns: { samples: [1500, 1600], unit: 'ns', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                wall_ns: { samples: [2000, 2100], unit: 'ns', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                gpu_execute_ms: { samples: [0.4, 0.42], unit: 'ms', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                kernel_submit_ms: { samples: [0.1, 0.12], unit: 'ms', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                mpix_per_sec: { samples: [20, 22], unit: 'MPix/s', polarity: 'higher', budget: 'latency', sampling: 'sampled' },
                instructions: { samples: [4200, 4210], polarity: 'lower', budget: 'instructions', sampling: 'sampled' },
                alloc_count: { samples: [0, 0], polarity: 'lower', budget: 'zero-tolerance', sampling: 'sampled' },
                p_core_ratio: { samples: [0.99, 1], polarity: 'higher', budget: 'latency', sampling: 'context' },
            },
            errored: [
                { benchmark: 'BM_Err', message: 'OOM' },
                { benchmark: 'BM_Skip', message: 'unsupported' },
                { benchmark: 'BM_Incomplete', message: 'incomplete repetitions for alloc_count' },
            ],
        });
    });

    it('scales manual time to nanoseconds and keeps allocator totals out of count comparisons', async () => {
        const { suite } = await Effect.runPromise(
            Report.decode(
                Formatter.formatJson({
                    context: { 'metrics/measurement': Formatter.formatJson({ alloc_count: { budget: 'zero-tolerance' }, total_allocated_bytes: { sampling: 'context', unit: 'bytes' }, net_heap_growth: { sampling: 'context', unit: 'bytes' } }) },
                    benchmarks: [
                        { name: 'native/manual_time', real_time: 0.5, time_unit: 'ms', alloc_count: 2, total_allocated_bytes: 256, net_heap_growth: -64 },
                        { name: 'unscaled', total_allocated_bytes: 500, net_heap_growth: 80 },
                    ],
                }),
                'memory',
                'out.json',
            ),
        );

        const [native, aggregate] = suite.benchmarks.map(({ metrics }) => metrics);

        expect(native?.['gpu_ns']?.samples).toStrictEqual([500_000]);
        expect(aggregate?.['total_allocated_bytes']?.sampling).toBe('context');
        expect(suite.forGate('stored').benchmarks.map(({ name }) => name)).toStrictEqual(['native/manual_time']);
    });

    it('reports iteration rows without measured samples as errored', async () => {
        const raw = Formatter.formatJson({ benchmarks: [{ name: 'BM_Empty', run_type: 'iteration' }] });
        const { suite } = await Effect.runPromise(Report.decode(raw, 'kernel_bench', 'out.json'));

        expect(suite.erroredEntries()).toStrictEqual([{ benchmark: 'BM_Empty', message: 'benchmark recorded no metrics' }]);
    });
});

describe('bench executor', () => {
    it('compares with the parent commit without a baseline, stores independent count rounds, ignores stored timing, and refuses memory and instruction regressions', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...benchTree, 'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }) }), { baselinesPath: 'baselines' });
        const baselinePath = join(workspace.root, 'baselines/cpp', `${platform}-${arch}-${availableParallelism()}`, 'kernel_bench.json');
        const ledger = join(workspace.root, 'ledger/decision.tsv');
        const task = { graph, project: 'kernel_bench', target: 'bench' };
        const check = (configuration?: string) => workspace.execute(runBench, { ...task, configuration }, { ledgerPath: 'ledger/decision.tsv' });

        workspace.committed();
        workspace.write({ 'benches/kernel/edited.cpp': '' });

        await expect(check()).resolves.toStrictEqual({ success: true });

        await check('update');
        workspace.committed();
        const stored = readFileSync(baselinePath, 'utf-8');
        const recorded = Schema.decodeSync(Suite.Json)(stored);
        vi.stubEnv('FIXTURE_BENCH_TIME_NS', '3000');

        await expect(check()).resolves.toStrictEqual({ success: true });

        vi.stubEnv('FIXTURE_BENCH_INSTRUCTIONS', '10300');

        await expect(check()).rejects.toSatisfy(refused(/instructions.*median-regression/u));
        await expect(check('update')).rejects.toSatisfy(refused(/floor-guard rejected loosened benchmark baseline/u));

        vi.stubEnv('FIXTURE_BENCH_INSTRUCTIONS', '10000');
        vi.stubEnv('FIXTURE_BENCH_ALLOCS', '1');

        await expect(check()).rejects.toSatisfy(refused(/zero-tolerance/u));

        const columns = recorded.benchmarks[0]?.metrics ?? {};

        expect({
            series: Record.keys(columns).toSorted(Order.String),
            rounds: columns['instructions']?.rounds?.map(({ length }) => length),
            held: readFileSync(baselinePath, 'utf-8'),
            reversions: readFileSync(ledger, 'utf-8').match(/\trevert\t/gu)?.length,
        }).toStrictEqual({ series: ['alloc_count', 'instructions'], rounds: [1, 1, 1, 1], held: stored, reversions: 2 });
    });

    it('compares with the parent commit when baselinesDir is unset and rejects errored or empty benchmark suites', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }),
            }),
        );
        workspace.committed();
        workspace.write({ 'benches/kernel/edited.cpp': '' });

        const result = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' });

        vi.stubEnv('FIXTURE_BENCH_ERROR', 'synthetic kernel failure');
        const errored = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        vi.stubEnv('FIXTURE_BENCH_EMPTY', '1');
        const empty = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        vi.stubEnv('MTL_DEBUG_LAYER', '1');
        const metalDiagnostic = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        expect([result.success, existsSync(join(workspace.root, 'build/release/benches/kernel/bench/kernel_bench.suite.json')), refused(/synthetic kernel failure/u)(errored), refused(/benchmark entries/u)(empty), refused(/Metal validation/u)(metalDiagnostic)]).toStrictEqual([true, true, true, true, true]);
    });
});
