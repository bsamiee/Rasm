import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/configured-tree';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

// --- [TESTS] ---------------------------------------------------------------------------

test('states roots, inputs, outputs, and working folders as workspace-relative posix paths, and keeps the static edge a list file states', async ({ configured }) => {
    const graph = await configured(
        {
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_subdirectory(libs/core)\nadd_subdirectory(libs/tool)\n',
            'libs/core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\ntarget_include_directories(core PUBLIC ../../include)\n',
            'libs/core/core.cpp': 'int one() { return 1; }\n',
            'libs/tool/CMakeLists.txt': 'project(tool LANGUAGES CXX)\nadd_executable(tool main.cpp)\ntarget_link_libraries(tool PRIVATE core)\n',
            'libs/tool/main.cpp': 'int main() { return 0; }\n',
            'include/one.h': 'int one();\n',
        },
        { folder: 'nested/tree' },
    );

    expect(Record.map(graph.nodes, ({ data }) => data.root)).toStrictEqual({ kit: 'nested/tree', core: 'nested/tree/libs/core', tool: 'nested/tree/libs/tool' });
    expect(Workspace.unportable(graph)).toStrictEqual([]);
    expect(graph.dependencies['tool']).toStrictEqual([{ source: 'tool', target: 'core', type: 'static' }]);
});
