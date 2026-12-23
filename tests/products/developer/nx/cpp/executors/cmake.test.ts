import { existsSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { describe, expect } from 'vitest';
import { test } from '#/tree';

// --- [FIXTURES] ------------------------------------------------------------------------

const TREE = { 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_subdirectory(core)\n', 'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\nadd_library(extra STATIC core.cpp)\n', 'core/core.cpp': 'int *none() { return 0; }\n' };
const LAUNCHER = 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=-*';

// --- [TESTS] ---------------------------------------------------------------------------

describe('cmake executor', () => {
    test.for([
        { case: 'a list file dropped a target since', extra: false, files: { 'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n' } },
        { case: 'the build folder is gone, as a restored graph leaves it', extra: true, change: (root: string) => rmSync(join(root, 'build'), { recursive: true }), files: {} },
    ])('builds again from one graph where $case', async ({ change, files, extra }, { workspace, graphed }) => {
        const graph = await graphed(TREE);
        const task = { graph, project: 'core', target: 'build' };
        await workspace.execute(runCmake, task);
        workspace.write(files);
        change?.(workspace.root);

        const { success } = await workspace.execute(runCmake, task);

        expect([success, existsSync(join(workspace.root, 'build/default/core/libcore.a'))]).toStrictEqual([true, true]);
        expect(existsSync(join(workspace.root, 'build/default/core/libextra.a'))).toBe(extra);
    });

    test('applies the fixes the fix preset exports to the sources, for a language it learned to check since the graph', async ({ workspace, graphed }) => {
        const fixing = { CMAKE_CXX_CLANG_TIDY: LAUNCHER, CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' };
        const files = { ...TREE, 'core/CMakeLists.txt': 'project(core LANGUAGES C CXX)\nadd_library(core STATIC core.cpp none.c)\n', 'core/none.c': 'int *none_of_c(void) { return 0; }\n' };
        const graph = await graphed(files, { presets: { fix: fixing } });
        await graphed({}, { presets: { fix: { ...fixing, CMAKE_C_CLANG_TIDY: `${LAUNCHER};--extra-arg=-std=c2y`, CMAKE_C_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes-c' } } });

        const { success } = await workspace.execute(runCmake, { graph, project: 'core', target: 'fix' });

        expect(success).toBe(true);
        expect(['core/core.cpp', 'core/none.c'].map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual(['int *none() { return nullptr; }\n', 'int *none_of_c(void) { return nullptr; }\n']);
    });
});
