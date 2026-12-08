import { cmake } from '@rasm/nx-cpp/executors/cmake';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { configuredGraph } from '#/configured-graph';
import { presets } from '#/presets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const tree = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nenable_testing()\nadd_subdirectory(passing)\nadd_subdirectory(failing)\nadd_subdirectory(untested)\n',
    'passing/CMakeLists.txt': 'project(passing LANGUAGES CXX)\nadd_executable(passing_test test.cpp)\nadd_test(NAME passing_test COMMAND passing_test)\n',
    'passing/test.cpp': 'int twice(int value) { return value * 2; }\n\nint main() { return twice(2) == 4 ? 0 : 1; }\n',
    'failing/CMakeLists.txt': 'project(failing LANGUAGES CXX)\nadd_executable(failing_test test.cpp)\nadd_test(NAME failing_test COMMAND failing_test)\n',
    'failing/test.cpp': 'int main() { return 1; }\n',
    'untested/CMakeLists.txt': 'project(untested LANGUAGES CXX)\nadd_library(untested STATIC untested.cpp)\n',
    'untested/untested.cpp': 'int two() { return 2; }\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it.extend('ready', { scope: 'file' }, async ({ fileWorkspace }) => ({
    workspace: fileWorkspace,
    graph: await configuredGraph(fileWorkspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }) })),
}));

describe('test', () => {
    test('runs for each project holding tests after that project builds, building no other project', ({ ready: { graph } }) => {
        const { tasks } = Workspace.taskGraph({ graph, projects: ['passing'], targets: ['test'] });

        expect([Record.keys(tasks).toSorted(), Record.keys(graph.nodes).filter((name) => 'test' in (graph.nodes[name]?.data.targets ?? {}))].map((names) => names.toSorted())).toStrictEqual([
            ['passing:build:default', 'passing:test:default'],
            ['failing', 'passing'],
        ]);
    });

    test('passes a built project holding a passing test, running no test of another project', async ({ ready: { workspace, graph } }) => {
        await workspace.execute(cmake, { graph, project: 'passing', target: 'build' });

        await expect(workspace.execute(cmake, { graph, project: 'passing', target: 'test' })).resolves.toStrictEqual({ success: true });
    });

    test('refuses with the exit of ctest a built project that holds a failing test', async ({ ready: { workspace, graph } }) => {
        await workspace.execute(cmake, { graph, project: 'failing', target: 'build' });

        await expect(workspace.execute(cmake, { graph, project: 'failing', target: 'test' })).rejects.toSatisfy(refused(/^ctest --preset default .*exited/u));
    });

    it('refuses with the exit of ctest a built project whose tests its test preset filters out, stating no tests an error', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }, { testPresets: [{ name: 'default', configurePreset: 'default', filter: { include: { name: 'absent' } }, execution: { noTestsAction: 'error' } }] }) }));
        await workspace.execute(cmake, { graph, project: 'passing', target: 'build' });

        await expect(workspace.execute(cmake, { graph, project: 'passing', target: 'test' })).rejects.toSatisfy(refused(/^ctest --preset default .*exited/u));
    });
});
