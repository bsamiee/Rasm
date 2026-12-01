import { join } from 'node:path';
import { it, type Workspace } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { cmake, preset, presets } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGE = join(import.meta.dirname, '../../../../../.config/cmake/package.cmake');
const CONFIG = "Checks: '-*,modernize-use-nullptr'\n";
const whole = { 'core/core.hpp': 'using Width = int;\n\nWidth twice(Width value);\n', 'core/core.cpp': '#include "core.hpp"\n\nWidth twice(Width value) { return value * 2; }\n' };
const partial = { 'core/core.hpp': 'Width twice(Width value);\n', 'core/core.cpp': 'using Width = int;\n#include "core.hpp"\n\nWidth twice(Width value) { return value * 2; }\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const write = (workspace: Workspace, kind: string, scope: string, files: Readonly<Record<string, string>>, variables: Readonly<Record<string, boolean>> = {}) =>
    workspace.write({
        'CMakeLists.txt': `cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nset(CMAKE_PROJECT_INCLUDE "${PACKAGE}")\nadd_subdirectory(core)\n`,
        'core/CMakeLists.txt': `project(core LANGUAGES CXX)\nadd_library(core ${kind} core.cpp)\ntarget_sources(core ${scope} FILE_SET headers TYPE HEADERS FILES core.hpp)\n`,
        'tidy.yaml': CONFIG,
        'CMakePresets.json': presets([preset('lint', { cacheVariables: { CMAKE_CXX_COMPILER: 'clang++', CMAKE_TRY_COMPILE_TARGET_TYPE: 'STATIC_LIBRARY', CMAKE_CXX_CLANG_TIDY: `clang-tidy;--config-file=\${sourceDir}/tidy.yaml`, ...variables } })]),
        ...files,
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('package.cmake in check--clang-tidy', () => {
    it.for([
        { kind: 'STATIC', scope: 'PUBLIC', variable: 'CMAKE_VERIFY_INTERFACE_HEADER_SETS', header: 'whole', files: whole, passes: true },
        { kind: 'STATIC', scope: 'PUBLIC', variable: 'CMAKE_VERIFY_INTERFACE_HEADER_SETS', header: 'partial', files: partial, passes: false },
        { kind: 'OBJECT', scope: 'PUBLIC', variable: 'CMAKE_VERIFY_INTERFACE_HEADER_SETS', header: 'whole', files: whole, passes: true },
        { kind: 'OBJECT', scope: 'PUBLIC', variable: 'CMAKE_VERIFY_INTERFACE_HEADER_SETS', header: 'partial', files: partial, passes: false },
        { kind: 'STATIC', scope: 'PRIVATE', variable: 'CMAKE_VERIFY_PRIVATE_HEADER_SETS', header: 'whole', files: whole, passes: true },
        { kind: 'STATIC', scope: 'PRIVATE', variable: 'CMAKE_VERIFY_PRIVATE_HEADER_SETS', header: 'partial', files: partial, passes: false },
        { kind: 'STATIC', scope: 'PRIVATE', variable: 'CMAKE_VERIFY_INTERFACE_HEADER_SETS', header: 'partial', files: partial, passes: true },
        { kind: 'STATIC', scope: 'PUBLIC', variable: 'CMAKE_DISABLE_PRECOMPILE_HEADERS', header: 'partial', files: partial, passes: true },
    ])('compiles each header of a file set alone, so a $header header a $kind library holds $scope decides ($passes) the check under $variable', async ({ kind, scope, variable, files, passes }, { workspace }) => {
        const graph = await write(workspace, kind, scope, files, { [variable]: true }).graph(cmake);

        const { success } = await workspace.run(graph, 'core', 'check--clang-tidy');

        expect(success).toBe(passes);
    });

    it('reads every unit again once the config file its launcher names changes', async ({ workspace }) => {
        const graph = await write(workspace, 'STATIC', 'PUBLIC', { ...whole, 'core/core.cpp': '#include "core.hpp"\n\nint *none() { return 0; }\n' }).graph(cmake);
        const warned = await workspace.run(graph, 'core', 'check--clang-tidy');

        const refused = await workspace.write({ 'tidy.yaml': `${CONFIG}WarningsAsErrors: '*'\n` }).run(graph, 'core', 'check--clang-tidy');

        expect([warned.success, refused.success]).toStrictEqual([true, false]);
    });
});
