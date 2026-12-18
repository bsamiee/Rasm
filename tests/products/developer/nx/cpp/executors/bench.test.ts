import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/configured-tree';

// --- [OPERATIONS] ----------------------------------------------------------------------

const report = (...rows: readonly object[]) => ({
    'report.json': Formatter.formatJson({
        context: { 'metrics/measurement': '{"alloc_count":{"budget":"zero-tolerance"},"instructions":{"budget":"instructions"}}' },
        benchmarks: rows.map((row) => ({ name: 'BM_Kernel', run_name: 'BM_Kernel', run_type: 'iteration', real_time: 1000, cpu_time: 1000, time_unit: 'ns', alloc_count: 0, instructions: 10_000, ...row })),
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
                '#include <filesystem>\n#include <string_view>\n\nint main(int count, char** words) {\n    constexpr std::string_view flag = "--benchmark_out=";\n    for (int index = 1; index < count; ++index) {\n        const std::string_view word = words[index];\n        if (word.starts_with(flag)) { std::filesystem::copy_file("report.json", word.substr(flag.size())); }\n    }\n}\n',
            ...report({}),
        },
        { presets: { release: { CMAKE_BUILD_TYPE: 'Release' } } },
    );
    workspace.committed();
    return (configuration?: string) => workspace.execute(runBench, { graph, project: 'kernels', target: 'bench', configuration });
});

describe('bench executor', () => {
    it('gates counts against the recorded baseline and lets time move', async ({ workspace, measured }) => {
        await measured('update');
        workspace.write(report({ real_time: 3000, cpu_time: 3000 }));

        await expect(measured()).resolves.toStrictEqual({ success: true });
    });

    it.for([
        { case: 'one allocation over a baseline of none', files: report({ alloc_count: 1 }), refusal: /alloc_count/v },
        { case: 'three percent more instructions', files: report({ instructions: 10_300 }), refusal: /instructions/v },
        { case: 'a case that reports an error', files: report({ error_occurred: true, error_message: 'device lost' }), refusal: /device lost/v },
        { case: 'a report without cases', files: report(), refusal: /benchmark entries/v },
    ])('refuses $case', async ({ files, refusal }, { workspace, measured }) => {
        await measured('update');
        workspace.write(files);

        await expect(measured()).rejects.toSatisfy(matchError(refusal));
    });

    it('compares with the parent commit where no baseline is recorded', async ({ workspace, measured }) => {
        await expect(measured()).resolves.toStrictEqual({ success: true });

        workspace.write(report({ alloc_count: 1 }));

        await expect(measured()).rejects.toSatisfy(matchError(/alloc_count/v));
    });

    it('refuses to measure under Metal validation', async ({ measured }) => {
        vi.stubEnv('MTL_DEBUG_LAYER', '1');

        await expect(measured()).rejects.toSatisfy(matchError(/MTL_DEBUG_LAYER/v));
    });
});
