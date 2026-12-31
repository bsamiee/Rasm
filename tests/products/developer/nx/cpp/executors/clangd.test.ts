import { readFileSync, symlinkSync } from 'node:fs';
import { join } from 'node:path';
import { clangdExecutor } from '@rasm/nx-cpp/executors/clangd/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter } from 'effect';
import { expect, vi } from 'vitest';
import { test } from '#/cmake-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const LINT = { presets: { lint: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' } } };

const TREE = {
    '.gitignore': '.cache\nbuild\n',
    '.clangd': 'CompileFlags: { Add: [-Icore, -Wall] }\n',
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\n',
    'core/count.h': '#pragma once\nstatic inline int count(void) { return 1; }\n',
    'core/reader.cpp': '#include "count.h"\n\nint read() { return count(); }\n',
    'core/apart.cpp': '#include <cstddef>\n\nstd::size_t apart() { return 2; }\n',
    'core/cstddef/note.h': '#pragma once\n',
};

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

test('shares one scan for equivalent commands and arguments relative to the database', async ({ workspace, graphed }) => {
    vi.stubEnv('XDG_CACHE_HOME', join(workspace.root, '.cache', 'store'));
    const graph = await graphed({ ...TREE, 'core/options.rsp': '-Wall\n' }, LINT);
    workspace.committed();
    workspace.commands({
        'clang-scan-deps': `
printf '%s\\n' "$@" >> scan.log
printf '%s\\n' '{"modules":[],"translation-units":[{"commands":[{"file-deps":["reader.cpp","count.h"]}]}]}'
`,
    });

    const database = 'build/compile_commands.json';
    const logged = vi.spyOn(console, 'log').mockReturnValue(undefined);

    const read = (entry: { readonly command: string; readonly arguments?: readonly string[] }) => {
        workspace.write({ [database]: Formatter.formatJson([{ directory: '../core', file: 'reader.cpp', ...entry }]) });
        return workspace.execute(clangdExecutor, { graph, project: 'kit', target: 'check--cpp-clangd' }, { database, __unparsed__: ['core/reader.cpp'] });
    };

    const command = 'clang++ -DNAME="left && right" @options.rsp -c reader.cpp';
    await read({ command });
    await read({ command: 'clang++ -DOTHER -c reader.cpp', arguments: ['clang++', '-DNAME=left && right', '@options.rsp', '-c', 'reader.cpp'] });
    await read({ command: `${command} && echo done` });

    const scans = () => readFileSync(join(workspace.root, 'core/scan.log'), 'utf-8');
    const first = scans();

    expect(first).toBe('-j\n1\n-format=experimental-full\n--\nclang++\n-DNAME=left && right\n@options.rsp\n-c\nreader.cpp\n');
    expect(logged.mock.calls.flat()).toContain('1 files covered: 0 read, 1 unchanged');
    expect(logged.mock.calls.at(-1)).toContain('1 files covered: 1 read, 0 unchanged');

    workspace.write({ 'core/options.rsp': '-Wall\n-DMORE\n' });
    await read({ command });

    expect(scans()).toBe(first.repeat(2));
});

test('uses the editor path and its compile flags through a linked directory', async ({ workspace, graphed }) => {
    const graph = await graphed({ ...TREE, '.clangd': 'If: { PathMatch: "headers/.*" }\nCompileFlags: { Add: [-Wunused-variable] }\n', 'core/apart.cpp': 'int apart() { int unused = 1; return 2; }\n' }, LINT);
    symlinkSync(join(workspace.root, 'core'), join(workspace.root, 'headers'), 'junction');
    workspace.committed();
    const selected = workspace.execute(clangdExecutor, { graph, project: 'kit', target: 'check--cpp-clangd' }, { __unparsed__: ['headers/apart.cpp'] });

    await expect(selected).rejects.toSatisfy(matchError(/headers\/apart\.cpp:1:19: warning: Unused variable 'unused'/v));
});

it('refuses a file clangd shows a finding in', async ({ reading }) => {
    await expect(reading({ 'core/apart.cpp': 'int apart() { int unused = 1; return 2; }\n' })).rejects.toSatisfy(matchError(/core\/apart\.cpp:1:19: warning: Unused variable 'unused'/v));
});
