import { existsSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { cmakeExecutor } from '@rasm/nx-cpp/executors/cmake/executor';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cmake-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const LAUNCHER = 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=-*';
const TREE = { 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_subdirectory(core)\n', 'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\nadd_library(extra STATIC core.cpp)\n', 'core/core.cpp': 'int *none() { return 0; }\n' };

// --- [TESTS] ---------------------------------------------------------------------------

describe('cmake executor', () => {
    describe('in one batch', () => {
        const member = (name: string, source: string, ...links: readonly string[]) => ({
            [`${name}/CMakeLists.txt`]: `project(${name} LANGUAGES CXX)\nfile(GLOB sources CONFIGURE_DEPENDS *.cpp)\nadd_library(${name} SHARED \${sources})\ntarget_link_libraries(${name} PRIVATE ${links.join(' ')})\nadd_custom_command(TARGET ${name} POST_BUILD COMMAND \${CMAKE_COMMAND} -E true COMMENT "Stamping")\n`,
            [`${name}/${name}.cpp`]: source,
        });

        const files = {
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES CXX)\nadd_subdirectory(base)\nadd_subdirectory(user)\nadd_subdirectory(apart)\n',
            ...member('base', 'int *none() { return 0; }\n'),
            ...member('user', 'int one() { return 1; }\n', 'base'),
            ...member('apart', 'int two() { return 2; }\n'),
        };

        const projects = ['base', 'user', 'apart'] as const;

        const outcomes = (results: Readonly<Record<string, { readonly success: boolean; readonly status?: string; readonly terminalOutput: string }>>, finding: string) => Record.map(results, ({ success, status, terminalOutput }) => [status ?? success, terminalOutput.includes(finding)]);

        test('checks the units of each project alone, so a finding shows at the project holding it', async ({ workspace, graphed }) => {
            const graph = await graphed(files, { presets: { lint: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=*' } } });

            const together = await workspace.batch(cmakeExecutor, { graph, projects, target: 'check' });
            const alone = await workspace.batch(cmakeExecutor, { graph, projects: ['user'], target: 'check' });

            expect(outcomes(together, 'modernize-use-nullptr')).toStrictEqual({ 'base:check:lint': [false, true], 'user:check:lint': [true, false], 'apart:check:lint': [true, false] });
            expect(outcomes(alone, 'modernize-use-nullptr')).toStrictEqual({ 'user:check:lint': [true, false] });
        });

        test('fails the project whose step failed, skips the one it stops and builds the rest', async ({ workspace, graphed }) => {
            const graph = await graphed({ ...files, 'base/base.cpp': 'int broken = missing;\n' });

            const results = await workspace.batch(cmakeExecutor, { graph, projects, target: 'build' });

            expect(outcomes(results, 'missing')).toStrictEqual({ 'base:build:default': [false, true], 'user:build:default': ['skipped', false], 'apart:build:default': [true, false] });
        });
    });

    test('shows each step of one project as it ends, and returns what the steps reported', async ({ workspace, graphed }) => {
        const step = (output: string, ...commands: readonly string[]) => `add_custom_command(OUTPUT ${output} COMMENT ${output} VERBATIM ${commands.map((command) => `COMMAND ${command}`).join(' ')} COMMAND \${CMAKE_COMMAND} -E touch ${output}`;

        const graph = await graphed({
            'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(kit LANGUAGES NONE)\nadd_subdirectory(core)\n',
            'core/CMakeLists.txt': `project(core LANGUAGES NONE)\n${step('first', '${CMAKE_COMMAND} -E echo reported')})\n${step('second', 'sh -c "for turn in $(seq 200); do [ -e shown ] && exit; sleep 0.05; done; exit 1"')} DEPENDS first)\nadd_custom_target(core ALL DEPENDS second)\n`,
        });

        const logged = vi.spyOn(console, 'log').mockImplementation((line: string) => {
            workspace.write(/\] first$/mv.test(line) ? { 'build/default/core/shown': '' } : {});
        });

        const { success, result } = await workspace.execute(cmakeExecutor, { graph, project: 'core', target: 'build' });

        expect({ success, reported: result.terminalOutput.trim(), steps: logged.mock.calls.flatMap(([line]) => String(line).match(/(?<=^\[\d\/\d\] ).*/gmv) ?? []) }).toStrictEqual({ success: true, reported: 'reported', steps: ['first', 'second'] });
    });

    test.for([
        { case: 'a list file dropped a target since', extra: false, files: { 'core/CMakeLists.txt': 'project(core LANGUAGES CXX)\nadd_library(core STATIC core.cpp)\n' } },
        { case: 'the build folder is gone, as a restored graph leaves it', extra: true, change: (root: string) => rmSync(join(root, 'build'), { recursive: true }), files: {} },
    ])('builds again from one graph where $case', async ({ change, files, extra }, { workspace, graphed }) => {
        const graph = await graphed(TREE);
        const task = { graph, project: 'core', target: 'build' };
        await workspace.execute(cmakeExecutor, task);
        workspace.write(files);
        change?.(workspace.root);

        const { success } = await workspace.execute(cmakeExecutor, task);

        expect([success, existsSync(join(workspace.root, 'build/default/core/libcore.a'))]).toStrictEqual([true, true]);
        expect(existsSync(join(workspace.root, 'build/default/core/libextra.a'))).toBe(extra);
    });

    test('applies the fixes the fix preset exports to the sources, for a language it learned to check since the graph', async ({ workspace, graphed }) => {
        const fixing = { CMAKE_CXX_CLANG_TIDY: LAUNCHER, CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' };
        const files = { ...TREE, 'core/CMakeLists.txt': 'project(core LANGUAGES C CXX)\nadd_library(core STATIC core.cpp none.c)\n', 'core/none.c': 'int *none_of_c(void) { return 0; }\n' };
        const graph = await graphed(files, { presets: { fix: fixing } });
        await graphed({}, { presets: { fix: { ...fixing, CMAKE_C_CLANG_TIDY: `${LAUNCHER};--extra-arg=-std=c2y`, CMAKE_C_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes-c' } } });

        const { success } = await workspace.execute(cmakeExecutor, { graph, project: 'core', target: 'fix' });

        expect(success).toBe(true);
        expect(['core/core.cpp', 'core/none.c'].map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual(['int *none() { return nullptr; }\n', 'int *none_of_c(void) { return nullptr; }\n']);
    });
});
