import { createDependencies, createNodes } from '@rasm/nx-cmake';
import { it } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const cmake = { createNodes, createDependencies };
const members = {
    'CMakePresets.json': JSON.stringify({
        version: 10,
        configurePresets: [{ name: 'default', generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}` }],
        workflowPresets: [{ name: 'default', steps: [{ type: 'configure', name: 'default' }] }],
    }),
    'clients/CMakeLists.txt': 'project(clients LANGUAGES CXX)\nadd_library(clients STATIC clients.cpp)\n',
    'clients/clients.cpp': 'int one() { return 1; }\n',
    'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n',
    'core/core.cpp': 'int one();\n\nint two() { return one() + 1; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('link edges', () => {
    it('makes a link the member list file states a static edge from that file', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...members,
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(clients)\nadd_subdirectory(core)\n',
                'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_link_libraries(core PRIVATE clients)\n',
            })
            .graph(cmake);

        expect(graph.dependencies['core']).toStrictEqual([{ source: 'core', target: 'clients', type: 'static' }]);
    });

    it('makes a link to an alias another member adds, or through a function call naming its target, a static edge from the member list file', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...members,
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\ninclude(cmake/fuzz.cmake)\nadd_subdirectory(clients)\nadd_subdirectory(core)\nadd_subdirectory(fuzz)\n',
                'cmake/fuzz.cmake': `function(add_fuzz name)\n    cmake_parse_arguments(PARSE_ARGV 1 fuzz "" "" "SOURCES;LIBRARIES")\n    add_library(\${name} OBJECT \${fuzz_SOURCES})\n    target_link_libraries(\${name} PRIVATE \${fuzz_LIBRARIES})\nendfunction()\n`,
                'clients/CMakeLists.txt': 'project(clients LANGUAGES CXX)\nadd_library(clients STATIC clients.cpp)\nadd_library(fixture::clients ALIAS clients)\n',
                'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_link_libraries(core PRIVATE "fixture::clients")\n',
                'fuzz/CMakeLists.txt': 'project(fuzz LANGUAGES CXX)\nadd_fuzz(fuzz_core SOURCES fuzz.cpp LIBRARIES core)\n',
                'fuzz/fuzz.cpp': 'int two();\n\nint three() { return two() + 1; }\n',
            })
            .graph(cmake);

        expect([graph.dependencies['core'], graph.dependencies['fuzz']]).toStrictEqual([[{ source: 'core', target: 'clients', type: 'static' }], [{ source: 'fuzz', target: 'core', type: 'static' }]]);
    });

    it("makes a list file path naming another member folder a static edge, leaving that member's requirements out of the workflows serving the reader", async ({ workspace }) => {
        const graph = await workspace
            .write({
                'CMakePresets.json': JSON.stringify({
                    version: 10,
                    configurePresets: [
                        { name: 'portable', generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}`, cacheVariables: { CMAKE_DISABLE_FIND_PACKAGE_Sdk: true } },
                        { name: 'hosted', generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}` },
                    ],
                    workflowPresets: ['portable', 'hosted'].map((name) => ({ name, steps: [{ type: 'configure', name }] })),
                }),
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(host)\nadd_subdirectory(checks)\n',
                'cmake/paths.cmake': 'set(FIXTURE_PATHS ON)\n',
                'host/CMakeLists.txt': 'project(host LANGUAGES CXX)\nfind_package(Sdk REQUIRED)\nadd_library(host SHARED host.cpp)\n',
                'host/host.cpp': 'int one() { return 1; }\n',
                'checks/CMakeLists.txt':
                    'project(checks LANGUAGES CXX)\nadd_library(headers INTERFACE)\ntarget_include_directories(headers INTERFACE "${CMAKE_SOURCE_DIR}/host" "${CMAKE_SOURCE_DIR}/cmake" "${CMAKE_CURRENT_SOURCE_DIR}/include")\nadd_executable(checks checks.cpp)\ntarget_link_libraries(checks PRIVATE headers)\n',
                'checks/checks.cpp': 'int main() { return 0; }\n',
            })
            .graph(cmake);
        expect(graph.dependencies['checks']).toStrictEqual([{ source: 'checks', target: 'host', type: 'static' }]);
        expect(graph.nodes['checks']?.data.targets?.['build--cmake']?.options).toMatchObject({ commands: expect.arrayContaining([expect.objectContaining({ command: expect.stringMatching(/ -- cmake --preset portable$/u) })]) });
        expect(graph.nodes['host']?.data.targets?.['build--cmake']?.options).toMatchObject({ commands: expect.arrayContaining([expect.objectContaining({ command: expect.stringMatching(/ -- cmake --preset hosted$/u) })]) });
    });

    it('makes a link an ancestor list file states an implicit edge, as its file lies outside the source project', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...members,
                'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(clients)\nadd_subdirectory(core)\ntarget_link_libraries(core PRIVATE clients)\n',
            })
            .graph(cmake);

        expect(graph.dependencies['core']).toStrictEqual([{ source: 'core', target: 'clients', type: 'implicit' }]);
    });
});
