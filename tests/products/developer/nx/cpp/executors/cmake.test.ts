import { existsSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { join, posix } from 'node:path';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/configured-graph';

const { it } = Workspace;
const { configuredGraph, presets, tree } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const nested = Record.mapKeys({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_INSTALL_PREFIX: `\${sourceDir}/stage` } }) }, (file) => posix.join('nested/proj', file));
const clangTree = { 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(libs/core)\n', 'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nadd_library(fixture_core STATIC core.cpp)\n', 'libs/core/core.cpp': 'int *none() { return 0; }\n' };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('cmake build', () => {
    it('builds the targets its own configure lists once a list file drops a target the graph read', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        workspace.write({ 'nested/proj/libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nfixture_library(fixture_core core.cpp)\n' });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'build' });

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/core/libfixture_core.a'))]).toStrictEqual([true, true]);
    });

    it('configures the tree of its preset where the workspace holds none, as a restored graph cache leaves it', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write(nested));
        rmSync(join(workspace.root, 'nested/proj/build'), { recursive: true });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_tool', target: 'build' });

        expect([success, existsSync(join(workspace.root, 'nested/proj/build/default/libs/tool/fixture_tool'))]).toStrictEqual([true, true]);
    });
});

describe('clang-tidy fix', () => {
    it('fix rewrites the project source from the fix preset export dir without removing change description files or mutating lint', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...clangTree,
                'CMakePresets.json': presets({
                    lint: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=*' },
                    fix: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=-*', CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' },
                }),
            }),
        );

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'fix' });
        const fixesDir = join(workspace.root, 'build/fix/fixes');

        expect([success, readFileSync(join(workspace.root, 'libs/core/core.cpp'), 'utf-8'), readFileSync(join(workspace.root, 'build/lint/CMakeCache.txt'), 'utf-8').includes('EXPORT_FIXES_DIR'), existsSync(fixesDir) && readdirSync(fixesDir, { recursive: true }).length > 0]).toStrictEqual([
            true,
            'int *none() { return nullptr; }\n',
            false,
            true,
        ]);
    });

    it('fix applies the fixes of a language whose launcher and export dir the preset gains after the graph was read', async ({ workspace }) => {
        const launcher = 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=-*';
        const graph = await configuredGraph(
            workspace.write({
                ...clangTree,
                'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES C CXX)\nadd_library(fixture_core STATIC core.cpp none.c)\n',
                'libs/core/none.c': 'int *none(void) { return 0; }\n',
                'CMakePresets.json': presets({ fix: { CMAKE_CXX_CLANG_TIDY: launcher, CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' } }),
            }),
        );
        workspace.write({ 'CMakePresets.json': presets({ fix: { CMAKE_CXX_CLANG_TIDY: launcher, CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes', CMAKE_C_CLANG_TIDY: `${launcher};--extra-arg=-std=c23`, CMAKE_C_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes-c' } }) });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'fix' });

        expect([success, readFileSync(join(workspace.root, 'libs/core/none.c'), 'utf-8')]).toStrictEqual([true, 'int *none(void) { return nullptr; }\n']);
    });
});
