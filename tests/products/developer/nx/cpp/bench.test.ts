import { runBench } from '@rasm/nx-cpp/executors/bench/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/configured-graph';

const { it } = Workspace;
const { configuredGraph, presets } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const benchTree = {
    '.gitignore': 'build/\n',
    'CMakeLists.txt': ['cmake_minimum_required(VERSION 4.5)', 'project(BenchFixture LANGUAGES CXX)', 'add_library(benchmark::benchmark INTERFACE IMPORTED)', 'add_subdirectory(benchmarks/kernel)', 'add_subdirectory(apps/plain)'].join('\n'),
    'benchmarks/kernel/CMakeLists.txt': ['project(kernel_bench LANGUAGES CXX)', 'add_library(kernel_support INTERFACE)', 'target_link_libraries(kernel_support INTERFACE benchmark::benchmark)', 'add_executable(kernel_bench main.cpp)', 'target_link_libraries(kernel_bench PRIVATE kernel_support)'].join('\n'),
    'benchmarks/kernel/main.cpp': 'int main() { return 0; }\n',
    'apps/plain/CMakeLists.txt': ['project(plain_app LANGUAGES CXX)', 'add_executable(plain_app main.cpp)'].join('\n'),
    'apps/plain/main.cpp': 'int main() { return 0; }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('bench inference', () => {
    it('infers bench strictly for Release presets of executable targets linked against imported benchmark::benchmark', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...benchTree, 'CMakePresets.json': presets({ debug: { CMAKE_BUILD_TYPE: 'Debug' }, relwithdebinfo: { CMAKE_BUILD_TYPE: 'RelWithDebInfo' }, release: { CMAKE_BUILD_TYPE: 'Release' }, 'release-alt': { CMAKE_BUILD_TYPE: 'Release' } }) }), {
            outputPath: '.artifacts/cmake/{projectName}',
        });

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
        }).toStrictEqual({ plainBench: undefined, tags: ['bench:headless'], host: undefined, executor: '@rasm/nx-cpp:bench', cache: undefined, parallelism: false, defaultConfiguration: 'release', configurations: ['paired', 'release', 'release-alt', 'smoke', 'update', 'update-force'] });

        await expect(workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'release' })).resolves.toMatchObject({
            tree: '.',
            presets: [{ configure: 'release', build: ['--preset', 'release'] }],
            executables: ['build/release/benchmarks/kernel/kernel_bench'],
            outputDir: '.artifacts/cmake/kernel_bench/bench',
        });
        await expect(workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'update' })).resolves.toMatchObject({ executables: ['build/release/benchmarks/kernel/kernel_bench'], updateBaseline: true });
        await expect(workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench', configuration: 'smoke' })).resolves.toMatchObject({ smoke: true });
    });

    it('records benchmark host metadata from linked host packages without unapproved tags', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...benchTree,
                'benchmarks/kernel/CMakeLists.txt': [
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

        expect([graph.nodes['kernel_bench']?.data.tags, graph.nodes['kernel_bench']?.data.metadata?.['host']]).toStrictEqual([['bench:host'], 'rhino']);
    });

    it('falls back to member directory bench folder when options omit outputPath', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...benchTree, 'CMakePresets.json': presets({ release: { CMAKE_BUILD_TYPE: 'Release' } }) }));

        await expect(workspace.targetOptions(runBench.options, { graph, project: 'kernel_bench', target: 'bench' })).resolves.toMatchObject({ outputDir: 'build/release/benchmarks/kernel/bench', executables: ['build/release/benchmarks/kernel/kernel_bench'] });
    });
});
