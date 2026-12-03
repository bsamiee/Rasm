import type { ProjectGraph } from '@nx/devkit';
import { createDependencies, createNodes } from '@rasm/nx-cmake';
import { ClangTidy, execute as tidy } from '@rasm/nx-cmake/executors/clang-tidy';
import { Cmake, execute } from '@rasm/nx-cmake/executors/cmake';
import { Configure, execute as configure } from '@rasm/nx-cmake/executors/configure';
import { targetOptions, type Workspace } from '@rasm/testing/nx';
import { Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const cmake = { createNodes, createDependencies };
const tree = {
    'CMakeLists.txt': `cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nenable_testing()\ninclude(cmake/helpers.cmake)\nforeach(member IN ITEMS core tool)\n    add_subdirectory(libs/\${member})\nendforeach()\noption(FIXTURE_EXAMPLES "" OFF)\nif(FIXTURE_EXAMPLES)\n    add_subdirectory(examples)\nendif()\n`,
    'cmake/helpers.cmake': `function(fixture_library name)\n    add_library(\${name} STATIC \${ARGN})\nendfunction()\n`,
    'libs/core/CMakeLists.txt': `set(named fixture_core)\nproject(\${named} LANGUAGES CXX)\nfixture_library(\${PROJECT_NAME} core.cpp)\nadd_executable(fixture_core_test test.cpp)\ntarget_link_libraries(fixture_core_test PRIVATE fixture_core)\nadd_test(NAME fixture_core_test COMMAND fixture_core_test)\n`,
    'libs/core/core.cpp': 'int one() { return 1; }\n',
    'libs/core/test.cpp': 'int one();\n\nint main() { return one() == 1 ? 0 : 1; }\n',
    'libs/tool/CMakeLists.txt': `project(fixture_tool VERSION 0.1.0 LANGUAGES CXX)\nset(linked fixture_core)\nadd_executable(fixture_tool main.cpp)\ntarget_link_libraries(fixture_tool PRIVATE \${linked})\ninstall(TARGETS fixture_tool)\n`,
    'libs/tool/main.cpp': 'int one();\n\nint main() { return one() == 1 ? 0 : 1; }\n',
    'examples/CMakeLists.txt': 'project(fixture_examples LANGUAGES CXX)\nadd_executable(fixture_example main.cpp)\n',
    'examples/main.cpp': 'int main() { return 0; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const presets = (configurations: Readonly<Record<string, Readonly<Record<string, unknown>>>>, extra: Readonly<Record<string, unknown>> = {}) =>
    JSON.stringify({
        version: 10,
        configurePresets: Record.collect(configurations, (name, cacheVariables) => ({ name, generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}`, cacheVariables })),
        buildPresets: Record.keys(configurations).map((name) => ({ name, configurePreset: name })),
        testPresets: Record.keys(configurations).map((name) => ({ name, configurePreset: name })),
        workflowPresets: Record.keys(configurations).map((name) => ({ name, steps: ['configure', 'build', 'test'].map((type) => ({ type, name })) })),
        ...extra,
    });

const ran = (workspace: Workspace, graph: ProjectGraph, project: string, target: string, configuration?: string) => targetOptions(Cmake, graph, project, target, configuration).then((options) => execute(options, workspace.context(graph, project, target, configuration)));

const tidied = (workspace: Workspace, graph: ProjectGraph, project: string, target: string) => targetOptions(ClangTidy, graph, project, target).then((options) => tidy(options, workspace.context(graph, project, target)));

const typegens = (workspace: Workspace, graph: ProjectGraph) =>
    Promise.all(Record.keys(Record.filter(graph.nodes, ({ data }) => data.targets?.['typegen--cmake'] !== undefined)).map((project) => targetOptions(Configure, graph, project, 'typegen--cmake').then((options) => configure(options, workspace.context(graph, project, 'typegen--cmake')))));

const configuredGraph = (workspace: Workspace, options?: { readonly outputPath?: string }) =>
    workspace
        .graph(cmake, options)
        .then((graph) => typegens(workspace, graph))
        .then(() => workspace.graph(cmake, options));

// --- [EXPORTS] -------------------------------------------------------------------------

export { cmake, configuredGraph, presets, ran, tidied, tree, typegens };
