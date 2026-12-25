import { join } from 'node:path';
import { clangdExecutor } from '@rasm/nx-cpp/executors/clangd/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { expect, vi } from 'vitest';
import { test } from '#/cmake-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const TREE = {
    '.gitignore': '.cache\nbuild\n',
    '.clangd': 'CompileFlags: { Add: [-Icore, -Wall] }\n',
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\n',
    'core/count.h': '#pragma once\nstatic inline int count(void) { return 1; }\n',
    'core/reader.cpp': '#include "count.h"\n\nint read() { return count(); }\n',
    'core/apart.cpp': '#include <cstddef>\n\nstd::size_t apart() { return 2; }\n',
    'core/cstddef/note.h': '#pragma once\n',
};
const LINT = { presets: { lint: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' } } };

const it = test.extend('reading', ({ workspace, graphed }) => {
    vi.stubEnv('XDG_CACHE_HOME', join(workspace.root, '.cache', 'store'));
    return async (files: Readonly<Record<string, string>> = {}) => {
        const graph = await graphed({ ...TREE, ...files }, LINT);
        workspace.committed();
        const logged = vi.spyOn(console, 'log').mockReturnValue(undefined);
        await workspace.execute(clangdExecutor, { graph, project: 'kit', target: 'check--cpp-clangd' });
        return logged.mock.calls.flat().join('\n');
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('reads again only the files whose content or includes changed', async ({ reading }) => {
    await expect(reading()).resolves.toContain('4 files covered: 4 read, 0 unchanged');
    await expect(reading({ 'core/count.h': '#pragma once\nstatic inline int count(void) { return 3; }\n' })).resolves.toContain('4 files covered: 2 read, 2 unchanged');
});

it('refuses a file clangd shows a finding in', async ({ reading }) => {
    await expect(reading({ 'core/apart.cpp': 'int apart() { int unused = 1; return 2; }\n' })).rejects.toSatisfy(matchError(/core\/apart\.cpp:1:19: warning: Unused variable 'unused'/v));
});
