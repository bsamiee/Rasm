import { posix } from 'node:path';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Array, Order, Record, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/fixtures';

const { it } = Workspace;
const { configuredGraph, presets } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const members = {
    'CMakePresets.json': presets({ default: {} }),
    'cmake/fuzz.cmake': `function(add_fuzz name)\n    cmake_parse_arguments(PARSE_ARGV 1 fuzz "" "" "SOURCES;LIBRARIES")\n    add_library(\${name} OBJECT \${fuzz_SOURCES})\n    target_link_libraries(\${name} PRIVATE \${fuzz_LIBRARIES})\nendfunction()\n`,
    'clients/CMakeLists.txt': 'project(clients LANGUAGES CXX)\nadd_library(clients STATIC clients.cpp)\nadd_library(fixture::clients ALIAS clients)\n',
    'clients/clients.cpp': 'int one() { return 1; }\n',
    'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n',
    'core/core.cpp': 'int one();\n\nint two() { return one() + 1; }\n',
    'fuzz/CMakeLists.txt': 'project(fuzz LANGUAGES CXX)\nadd_fuzz(fuzz_core SOURCES fuzz.cpp LIBRARIES core)\n',
    'fuzz/fuzz.cpp': 'int two();\n\nint three() { return two() + 1; }\n',
    'headers/CMakeLists.txt': `add_library(headers INTERFACE)\ntarget_sources(headers INTERFACE FILE_SET HEADERS BASE_DIRS \${CMAKE_CURRENT_SOURCE_DIR} FILES headers.hpp)\n`,
    'headers/headers.hpp': 'int one();\n',
};
const root = 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\ninclude(cmake/fuzz.cmake)\nadd_subdirectory(clients)\nadd_subdirectory(core)\nadd_subdirectory(fuzz)\nadd_subdirectory(headers)\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('link edges', () => {
    it('makes a link to an alias, or through a function a module declares, a static edge from the list file opening the call', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...members, 'CMakeLists.txt': root, 'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_link_libraries(core PRIVATE fixture::clients)\n' }));

        expect([graph.dependencies['core'], graph.dependencies['fuzz']]).toStrictEqual([[{ source: 'core', target: 'clients', type: 'static' }], [{ source: 'fuzz', target: 'core', type: 'static' }]]);
    });

    it('makes a link an ancestor list file states an implicit edge, as its file lies outside the source project', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...members, 'CMakeLists.txt': `${root}target_link_libraries(core PRIVATE clients)\n` }));

        expect(graph.dependencies['core']).toStrictEqual([{ source: 'core', target: 'clients', type: 'implicit' }]);
    });

    it('hashes the headers of an interface library a project links, which no project of its own builds', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...members, 'CMakeLists.txt': root, 'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_link_libraries(core PRIVATE headers)\n' }));

        expect(graph.nodes['core']?.data.targets?.['build']?.inputs).toContain('{workspaceRoot}/headers/headers.hpp');
    });

    it('links a project to the project owning its interface library without inferring a build for the library', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...members,
                'CMakeLists.txt': `${root}add_subdirectory(base_headers)\n`,
                'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_link_libraries(core PRIVATE headers)\n',
                'headers/CMakeLists.txt': `project(headers LANGUAGES CXX)\nadd_library(headers INTERFACE)\ntarget_include_directories(headers INTERFACE \${CMAKE_CURRENT_SOURCE_DIR})\ntarget_link_libraries(headers INTERFACE base_headers)\n`,
                'base_headers/CMakeLists.txt': 'project(base_headers LANGUAGES CXX)\nadd_library(base_headers INTERFACE)\n',
            }),
        );

        expect([graph.nodes['headers']?.data.root, 'build' in (graph.nodes['headers']?.data.targets ?? {}), graph.dependencies['core'], graph.dependencies['headers']]).toStrictEqual([
            'headers',
            false,
            [{ source: 'core', target: 'headers', type: 'static' }],
            [{ source: 'headers', target: 'base_headers', type: 'static' }],
        ]);
    });

    it('links a project to each target an add_dependencies call names, one depending on another', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...members,
                'CMakeLists.txt': root,
                'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_link_libraries(core PRIVATE clients)\n',
                'fuzz/CMakeLists.txt': 'project(fuzz LANGUAGES CXX)\nadd_library(fuzz_core OBJECT fuzz.cpp)\nadd_dependencies(fuzz_core core clients)\n',
            }),
        );

        expect(Array.sort(graph.dependencies['fuzz'] ?? [], Order.mapInput(Order.String, Struct.get('target')))).toStrictEqual([
            { source: 'fuzz', target: 'clients', type: 'static' },
            { source: 'fuzz', target: 'core', type: 'static' },
        ]);
    });

    it('infers no project and no edge from list files the workspace ignores, which no task can hash', async ({ workspace }) => {
        const ignored = { ...members, 'CMakeLists.txt': root.replaceAll('add_subdirectory(', 'add_subdirectory(.cache/') };
        const graph = await configuredGraph(workspace.write({ '.gitignore': '.cache\n', ...Record.mapKeys(ignored, (file) => (/^(?:clients|core|fuzz|headers)\//u.test(file) ? posix.join('.cache', file) : file)) }));

        expect([Record.keys(graph.nodes), graph.dependencies]).toStrictEqual([['Fixture'], { Fixture: [] }]);
    });
});
