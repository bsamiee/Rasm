import { NxError } from '@rasm/nx/runtime';
import { refused } from '@rasm/testing/errors';
import { it, taskGraph } from '@rasm/testing/nx';
import { Schema } from 'effect';
import { describe, expect } from 'vitest';
import { configuredGraph, presets, ran } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const tree = {
    'CMakePresets.json': presets({ default: {} }),
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nenable_testing()\nadd_subdirectory(passing)\nadd_subdirectory(failing)\nadd_subdirectory(untested)\n',
    'passing/CMakeLists.txt': 'project(passing LANGUAGES CXX)\nadd_executable(passing_test test.cpp)\nadd_test(NAME passing_test COMMAND passing_test)\n',
    'passing/test.cpp': 'int twice(int value) { return value * 2; }\n\nint main() { return twice(2) == 4 ? 0 : 1; }\n',
    'failing/CMakeLists.txt': 'project(failing LANGUAGES CXX)\nadd_executable(failing_test test.cpp)\nadd_test(NAME failing_test COMMAND failing_test)\n',
    'failing/test.cpp': 'int main() { return 1; }\n',
    'untested/CMakeLists.txt': 'project(untested LANGUAGES CXX)\nadd_library(untested STATIC untested.cpp)\n',
    'untested/untested.cpp': 'int two() { return 2; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('test--ctest', () => {
    it('runs for each project holding tests after that project builds, building no other project', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(tree));

        const { tasks } = taskGraph(graph, ['passing'], ['test']);

        expect([Object.keys(tasks).toSorted(), Object.keys(graph.nodes).filter((name) => 'test--ctest' in (graph.nodes[name]?.data.targets ?? {}))].map((names) => names.toSorted())).toStrictEqual([
            ['passing:build--cmake:default', 'passing:test', 'passing:test--ctest:default'],
            ['failing', 'passing'],
        ]);
    });

    it('passes a built project holding a passing test, running no test of another project', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(tree));
        await ran(workspace, graph, 'passing', 'build--cmake');

        await expect(ran(workspace, graph, 'passing', 'test--ctest')).resolves.toStrictEqual({ success: true });
    });

    it.for([
        { case: 'holds a failing test', member: 'failing', tests: {} },
        { case: 'holds tests its test preset filters out, stating no tests an error', member: 'passing', tests: { filter: { include: { name: 'absent' } }, execution: { noTestsAction: 'error' } } },
    ])('refuses with the exit of ctest a built project that $case', async ({ member, tests }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: {} }, { testPresets: [{ name: 'default', configurePreset: 'default', ...tests }] }) }));
        await ran(workspace, graph, member, 'build--cmake');

        await expect(ran(workspace, graph, member, 'test--ctest')).rejects.toSatisfy(refused(Schema.Struct({ ...NxError.fields, subject: Schema.String.check(Schema.isPattern(/^ctest --preset default /u)), reason: Schema.TaggedStruct('Exited', {}) })));
    });
});
