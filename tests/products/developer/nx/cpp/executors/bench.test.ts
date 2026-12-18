import { existsSync, readFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Order, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { Fixtures } from '#/configured-graph';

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
    'CMakeLists.txt': ['cmake_minimum_required(VERSION 4.5)', 'project(BenchFixture LANGUAGES CXX)', 'add_library(benchmark::benchmark INTERFACE IMPORTED)', 'add_subdirectory(benchmarks/kernel)', 'add_subdirectory(apps/plain)'].join('\n'),
    'benchmarks/kernel/CMakeLists.txt': ['project(kernel_bench LANGUAGES CXX)', 'add_library(kernel_support INTERFACE)', 'target_link_libraries(kernel_support INTERFACE benchmark::benchmark)', 'add_executable(kernel_bench main.cpp)', 'target_link_libraries(kernel_bench PRIVATE kernel_support)'].join('\n'),
    'benchmarks/kernel/main.cpp': `${BENCH_MAIN}\n`,
    'apps/plain/CMakeLists.txt': ['project(plain_app LANGUAGES CXX)', 'add_executable(plain_app main.cpp)'].join('\n'),
    'apps/plain/main.cpp': 'int main() { return 0; }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('bench executor', () => {
    it('compares with the parent commit without a baseline, stores independent count rounds, ignores stored timing, and refuses memory and instruction regressions', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...benchTree, 'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }) }));
        const baselinePath = join(workspace.root, 'benchmarks/baselines/cpp', `${platform}-${arch}-${availableParallelism()}`, 'kernel_bench.json');
        const ledger = join(workspace.root, 'benchmarks/ledger/decision.tsv');
        const task = { graph, project: 'kernel_bench', target: 'bench' };
        const check = (configuration?: string) => workspace.execute(runBench, { ...task, configuration });

        workspace.committed();
        workspace.write({ 'benchmarks/kernel/edited.cpp': '' });

        await expect(check()).resolves.toStrictEqual({ success: true });

        await check('update');
        workspace.committed();
        const stored = readFileSync(baselinePath, 'utf-8');
        const recorded = Schema.decodeSync(Suite.Json)(stored);
        vi.stubEnv('FIXTURE_BENCH_TIME_NS', '3000');

        await expect(check()).resolves.toStrictEqual({ success: true });

        vi.stubEnv('FIXTURE_BENCH_INSTRUCTIONS', '10300');

        await expect(check()).rejects.toSatisfy(matchError(/instructions.*median-regression/v));
        await expect(check('update')).rejects.toSatisfy(matchError(/floor-guard rejected loosened benchmark baseline/v));

        vi.stubEnv('FIXTURE_BENCH_INSTRUCTIONS', '10000');
        vi.stubEnv('FIXTURE_BENCH_ALLOCS', '1');

        await expect(check()).rejects.toSatisfy(matchError(/zero-tolerance/v));

        const columns = recorded.benchmarks[0]?.metrics ?? {};

        expect({ series: Record.keys(columns).toSorted(Order.String), rounds: columns['instructions']?.rounds?.map(({ length }) => length), held: readFileSync(baselinePath, 'utf-8'), reversions: readFileSync(ledger, 'utf-8').match(/\trevert\t/gv)?.length }).toStrictEqual({
            series: ['alloc_count', 'instructions'],
            rounds: [1, 1, 1, 1],
            held: stored,
            reversions: 2,
        });
    });

    it('compares with the parent commit without a stored baseline and rejects errored or empty benchmark suites', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...benchTree, 'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }) }));
        workspace.committed();
        workspace.write({ 'benchmarks/kernel/edited.cpp': '' });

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

        expect([result.success, existsSync(join(workspace.root, 'build/release/benchmarks/kernel/bench/kernel_bench.suite.json')), matchError(/synthetic kernel failure/v)(errored), matchError(/benchmark entries/v)(empty), matchError(/Metal validation/v)(metalDiagnostic)]).toStrictEqual([true, true, true, true, true]);
    });
});
