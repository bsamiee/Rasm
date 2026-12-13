import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { decodeGoogleBenchmark } from '@rasm/nx-cpp/executors/bench/decode';
import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { refused } from '@rasm/testing/nx/refused';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Formatter, Record, Schema } from 'effect';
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
    '    const char* tail = std::getenv("FIXTURE_BENCH_TAIL_NS");',
    '    const char* fail = std::getenv("FIXTURE_BENCH_ERROR");',
    '    const char* empty = std::getenv("FIXTURE_BENCH_EMPTY");',
    '    const double base = raw != nullptr ? std::atof(raw) : 1000.0;',
    '    const double alloc_val = allocs != nullptr ? std::atof(allocs) : 0.0;',
    '    const double instr_val = instr != nullptr ? std::atof(instr) : 10000.0;',
    '    const double tail_val = tail != nullptr ? std::atof(tail) : 0.0;',
    '    const int reps = dry_run ? 1 : repetitions;',
    '    std::FILE* file = std::fopen(out, "wb");',
    '    if (file == nullptr) { return 3; }',
    String.raw`    std::fprintf(file, "{\"benchmarks\":[");`,
    '    if (fail != nullptr && fail[0] != 0) {',
    String.raw`        std::fprintf(file, "{\"name\":\"BM_Kernel\",\"run_name\":\"BM_Kernel\",\"run_type\":\"iteration\",\"error_occurred\":true,\"error_message\":\"%s\",\"real_time\":0,\"cpu_time\":0,\"time_unit\":\"ns\"}", fail);`,
    '    } else if (empty == nullptr || empty[0] == 0) {',
    '        for (int rep = 0; rep < reps; ++rep) {',
    '            const double sample = (tail_val > 0.0 && rep >= reps * 3 / 4) ? tail_val : (base + static_cast<double>(rep % 3) * 0.5);',
    String.raw`            std::fprintf(file, "%s{\"name\":\"BM_Kernel/repeats:%d\",\"run_name\":\"BM_Kernel\",\"run_type\":\"iteration\",\"real_time\":%.3f,\"cpu_time\":%.3f,\"time_unit\":\"ns\",\"items_per_second\":%.3f,\"allocs_per_iter\":%.3f,\"instructions_per_iter\":%.3f,\"ipc\":3.5}", rep == 0 ? "" : ",", reps, sample, sample, 1e9 / sample, alloc_val, instr_val);`,
    '        }',
    '    }',
    String.raw`    std::fprintf(file, "]}\n");`,
    '    std::fclose(file);',
    '    return 0;',
    '}',
].join('\n');

const benchTree = {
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

        expect({
            plainBench,
            tags: graph.nodes['kernel_bench']?.data.tags,
            executor: benchTarget?.executor,
            cache: benchTarget?.cache,
            parallelism: benchTarget?.parallelism,
            defaultConfiguration: benchTarget?.defaultConfiguration,
            configurations: Record.keys(benchTarget?.configurations ?? {}).toSorted(),
        }).toStrictEqual({
            plainBench: undefined,
            tags: ['bench:headless'],
            executor: '@rasm/nx-cpp:bench',
            cache: false,
            parallelism: false,
            defaultConfiguration: 'release',
            configurations: ['release', 'release-alt', 'smoke', 'update'],
        });

        const release = await Workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'release' });

        await expect(Schema.decodePromise(runBench.options)(release)).resolves.toStrictEqual({
            tree: '.',
            presets: [{ configure: 'release', build: ['--preset', 'release'] }],
            executables: ['build/release/benches/kernel/kernel_bench'],
            outputDir: '.artifacts/cmake/kernel_bench/bench',
            baselinesDir: 'tests/benchmarks/baselines',
            ledgerPath: 'tests/benchmarks/ledger/decision.tsv',
            repetitions: 10,
            minWarmupTime: 0.25,
            alpha: 0.05,
            minDeltaRatio: 0.05,
            instructionMinDeltaRatio: 0.01,
            noiseFloorNs: 50,
            tailRatio: 0.1,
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

    it('tags a benchmark as hosted from its linked application SDK', async ({ workspace }) => {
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

        expect(graph.nodes['kernel_bench']?.data.tags).toStrictEqual(['bench:host']);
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
            context: { date: '2026-12-10T00:00:00Z', num_cpus: 16 },
            benchmarks: [
                { name: 'BM_Op/repeats:2', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1.5, real_time: 2, time_unit: 'us', allocs_per_iter: 0, instructions_per_iter: 4200, pcore_ratio: 0.99, gpu_execute_ms: 0.4, kernel_submit_ms: 0.1, mpix_per_sec: 20 },
                { name: 'BM_Op/repeats:2', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1600, real_time: 2100, time_unit: 'ns', allocs_per_iter: 0, instructions_per_iter: 4210, pcore_ratio: 1, gpu_execute_ms: 0.42, kernel_submit_ms: 0.12, mpix_per_sec: 22 },
                { name: 'BM_Op_mean', run_name: 'BM_Op', run_type: 'aggregate', cpu_time: 999, time_unit: 'us' },
                { name: 'BM_Err', run_name: 'BM_Err', run_type: 'iteration', error_occurred: true, error_message: 'OOM' },
                { name: 'BM_Skip', run_name: 'BM_Skip', run_type: 'iteration', skipped: true, skip_message: 'unsupported' },
                { name: 'BM_Incomplete', run_type: 'iteration', cpu_time: 100, allocs_per_iter: 0 },
                { name: 'BM_Incomplete', run_type: 'iteration', cpu_time: 101 },
            ],
        });

        const suite = await Effect.runPromise(decodeGoogleBenchmark(raw, 'kernel_bench', 'out.json'));

        expect({
            ecosystem: suite.ecosystem,
            host: suite.host,
            opMetrics: suite.benchmarks[0]?.metrics,
            errored: suite.erroredEntries(),
        }).toStrictEqual({
            ecosystem: 'cpp',
            host: { platform, arch, capturedAt: '2026-12-10T00:00:00Z', cpuCores: 16 },
            opMetrics: {
                cpu_time: { samples: [1500, 1600], unit: 'ns', polarity: 'lower', budget: 'latency' },
                real_time: { samples: [2000, 2100], unit: 'ns', polarity: 'lower', budget: 'latency' },
                gpu_execute_ms: { samples: [0.4, 0.42], unit: 'ms', polarity: 'lower', budget: 'latency' },
                kernel_submit_ms: { samples: [0.1, 0.12], unit: 'ms', polarity: 'lower', budget: 'latency' },
                mpix_per_sec: { samples: [20, 22], unit: 'MPix/s', polarity: 'higher', budget: 'latency' },
                instructions_per_iter: { samples: [4200, 4210], polarity: 'lower', budget: 'instructions' },
                allocs_per_iter: { samples: [0, 0], polarity: 'lower', budget: 'zero-tolerance' },
                pcore_ratio: { samples: [0.99, 1], polarity: 'higher', budget: 'latency' },
            },
            errored: [
                { benchmark: 'BM_Err', message: 'OOM' },
                { benchmark: 'BM_Skip', message: 'unsupported' },
                { benchmark: 'BM_Incomplete', message: 'incomplete repetitions for allocs_per_iter' },
            ],
        });
    });

    it('reports iteration rows without measured samples as errored', async () => {
        const raw = Formatter.formatJson({ benchmarks: [{ name: 'BM_Empty', run_type: 'iteration' }] });
        const suite = await Effect.runPromise(decodeGoogleBenchmark(raw, 'kernel_bench', 'out.json'));

        expect(suite.erroredEntries()).toStrictEqual([{ benchmark: 'BM_Empty', message: 'benchmark recorded no metrics' }]);
    });
});

describe('bench executor', () => {
    it('records the platform-arch baseline on the first gated run, updates it, gates latency, instruction, zero-alloc, tail, and git ratchet regressions, and appends ledger rows', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }),
            }),
            { baselinesPath: 'baselines' },
        );
        const baselineRelative = join('baselines/cpp', `${platform}-${arch}`, 'kernel_bench.json');
        const baselinePath = join(workspace.root, baselineRelative);
        const ledgerFile = join(workspace.root, 'ledger/decision.tsv');
        const outputPath = join(workspace.root, 'build/release/benches/kernel/bench/kernel_bench.json');

        const created = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' });
        const baselineExists = existsSync(baselinePath);
        const updated = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' });
        workspace.committed();
        const recorded = readFileSync(baselinePath, 'utf-8');

        const unchanged = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }, { ledgerPath: 'ledger/decision.tsv' });

        vi.stubEnv('FIXTURE_BENCH_TIME_NS', '1400');
        const regressedCheck = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }, { ledgerPath: 'ledger/decision.tsv' }).catch((error: unknown) => error);
        const loosenedSuite = await Effect.runPromise(decodeGoogleBenchmark(readFileSync(outputPath, 'utf-8'), 'kernel_bench', outputPath));
        const loosened = loosenedSuite.encode();
        workspace.write({ [baselineRelative]: loosened });
        const regressedUpdate = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' }).catch((error: unknown) => error);
        const gitRatchetPreservedDisk = readFileSync(baselinePath, 'utf-8') === loosened;
        workspace.write({ [baselineRelative]: recorded });
        vi.unstubAllEnvs();

        vi.stubEnv('FIXTURE_BENCH_ALLOCS', '1');
        const allocViolation = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        vi.stubEnv('FIXTURE_BENCH_INSTRUCTIONS', '10300');
        const instructionViolation = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        vi.stubEnv('FIXTURE_BENCH_TAIL_NS', '1800');
        const tailViolation = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }, { repetitions: 100 }).catch((error: unknown) => error);
        vi.unstubAllEnvs();

        const filteredUpdate = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' }, { __unparsed__: ['--benchmark_filter=BM_Kernel'] }).catch((error: unknown) => error);
        const smoke = await workspace.execute(runBench, { graph, project: 'kernel_bench', target: 'bench' }, { smoke: true });

        expect({
            created: created.success,
            baselineExists,
            updated: updated.success,
            unchanged: unchanged.success,
            ledgerHasHeaderAndRows: existsSync(ledgerFile) && readFileSync(ledgerFile, 'utf-8').trim().split('\n').length > 1,
            ledgerRecordsRejectedRun: readFileSync(ledgerFile, 'utf-8').includes('\trevert\t'),
            regressedCheck: refused(/floor-guard rejected benchmark run/u)(regressedCheck),
            regressedUpdate: refused(/floor-guard rejected loosened benchmark baseline/u)(regressedUpdate),
            gitRatchetPreservedDisk,
            allocViolation: refused(/zero-tolerance/u)(allocViolation),
            instructionViolation: refused(/median-regression/u)(instructionViolation),
            tailViolation: refused(/tail-regression/u)(tailViolation),
            filteredUpdate: refused(/not a partial one/u)(filteredUpdate),
            smoke: smoke.success,
            baselineUntouched: readFileSync(baselinePath, 'utf-8') === recorded,
        }).toStrictEqual({
            created: true,
            baselineExists: true,
            updated: true,
            unchanged: true,
            ledgerHasHeaderAndRows: true,
            ledgerRecordsRejectedRun: true,
            regressedCheck: true,
            regressedUpdate: true,
            gitRatchetPreservedDisk: true,
            allocViolation: true,
            instructionViolation: true,
            tailViolation: true,
            filteredUpdate: true,
            smoke: true,
            baselineUntouched: true,
        });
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

        expect([result.success, existsSync(join(workspace.root, 'build/release/benches/kernel/bench/kernel_bench.json')), refused(/synthetic kernel failure/u)(errored), refused(/benchmark entries/u)(empty)]).toStrictEqual([true, true, true, true]);
    });
});
