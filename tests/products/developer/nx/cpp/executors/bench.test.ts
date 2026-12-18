import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter, Predicate, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/configured-tree';

// --- [OPERATIONS] ----------------------------------------------------------------------

const report = (counted: boolean, ...rows: readonly object[]) => ({
    [counted ? 'counted.json' : 'report.json']: Formatter.formatJson({
        context: { 'metrics/measurement': '{"alloc_count":{"budget":"zero-tolerance"},"instructions":{"budget":"instructions"}}', ...(counted ? { counting: 'true' } : { counting_environment: '{"BENCH_FIXTURE_COUNTING":"1"}' }) },
        benchmarks: rows.map((row) => ({ name: 'BM_Kernel', run_name: 'BM_Kernel', run_type: 'iteration', real_time: 1000, cpu_time: 1000, time_unit: 'ns', ...(counted ? { alloc_count: 0 } : { instructions: 10_000 }), ...row })),
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('measured', async ({ workspace, configured }) => {
    const graph = await configured(
        {
            '.gitignore': '.cache/\nbuild/\n',
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_library(benchmark::benchmark INTERFACE IMPORTED)\nadd_subdirectory(benchmarks/kernels)\n',
            'benchmarks/kernels/CMakeLists.txt': 'project(kernels LANGUAGES CXX)\nset(CMAKE_CXX_STANDARD 20)\nadd_executable(kernels main.cpp)\ntarget_link_libraries(kernels PRIVATE benchmark::benchmark)\n',
            'benchmarks/kernels/main.cpp':
                '#include <cstdlib>\n#include <filesystem>\n#include <string_view>\n\nint main(int count, char** words) {\n    constexpr std::string_view flag = "--benchmark_out=";\n    const auto* report = std::getenv("BENCH_FIXTURE_COUNTING") != nullptr ? "counted.json" : "report.json";\n    for (int index = 1; index < count; ++index) {\n        const std::string_view word = words[index];\n        if (word.starts_with(flag)) { std::filesystem::copy_file(report, word.substr(flag.size())); }\n    }\n}\n',
            ...report(false, {}),
            ...report(true, {}),
        },
        { presets: { release: { CMAKE_BUILD_TYPE: 'Release' } } },
    );
    const restored = join(workspace.root, 'restored.txt');
    workspace.write({ 'restored.txt': '' }).commands({ npm: 'exit 0', npx: `printf '%s\\n' "$*" >> '${restored}'\ncase "$*" in "nx run kernels:build:release") exec cmake --build build/release ;; esac` });
    workspace.committed();
    await workspace.execute(runCmake, { graph, project: 'kernels', target: 'build', configuration: 'release' });
    const { outputDir } = await workspace.targetOptions(runBench.options, { graph, project: 'kernels', target: 'bench', configuration: 'release' });
    return {
        run: (configuration: string) => workspace.execute(runBench, { graph, project: 'kernels', target: 'bench', configuration }),
        restored: () =>
            readFileSync(restored, 'utf-8')
                .split('\n')
                .filter((line) => line !== ''),
        published: () => Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(readFileSync(join(workspace.root, outputDir, 'kernels.suite.json'), 'utf-8')),
    };
});

describe('bench executor', () => {
    it('builds the merge base through the bench task graph and lets a head matching it pass', async ({ measured }) => {
        await expect(measured.run('release')).resolves.toStrictEqual({ success: true });

        expect({ restored: measured.restored(), compared: Predicate.hasProperty(measured.published(), 'comparisons') }).toStrictEqual({ restored: ['nx run kernels:build:release'], compared: true });
    });

    it.for([
        { case: 'three times the wall time of the merge base', files: report(false, { real_time: 3000, cpu_time: 3000 }), refusal: /wall_ns/v },
        { case: 'one allocation over a merge base of none', files: report(true, { alloc_count: 1 }), refusal: /alloc_count/v },
        { case: 'three percent more instructions', files: report(false, { instructions: 10_300 }), refusal: /instructions/v },
        { case: 'a case that reports an error', files: report(false, { error_occurred: true, error_message: 'device lost' }), refusal: /device lost/v },
        { case: 'a counting process skips a case', files: report(true, { skipped: true, skip_message: 'counting fixture unavailable' }), refusal: /counting fixture unavailable/v },
        { case: 'a counting process that reports no active benchmark hooks', files: { 'counted.json': Formatter.formatJson({ benchmarks: [{ name: 'BM_Kernel', cpu_time: 1000 }] }) }, refusal: /requires active benchmark allocation hooks/v },
        { case: 'a report without cases', files: report(false), refusal: /benchmark entries/v },
    ])('refuses $case', async ({ files, refusal }, { workspace, measured }) => {
        workspace.write(files);

        await expect(measured.run('release')).rejects.toSatisfy(matchError(refusal));
    });

    it('runs the workspace once under smoke even when counting is available', async ({ workspace, measured }) => {
        workspace.write(report(true, { error_occurred: true, error_message: 'smoke started a counting process' }));

        await expect(measured.run('smoke')).resolves.toStrictEqual({ success: true });

        expect({ restored: measured.restored(), base: Predicate.hasProperty(measured.published(), 'base') }).toStrictEqual({ restored: [], base: false });
    });

    it('refuses to measure under Metal validation', async ({ measured }) => {
        vi.stubEnv('MTL_DEBUG_LAYER', '1');

        await expect(measured.run('release')).rejects.toSatisfy(matchError(/MTL_DEBUG_LAYER/v));
    });
});
