import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createDependencies, createNodes } from '@rasm/nx-cmake';
import { it } from '@rasm/testing/nx';
import { Predicate } from 'effect';
import { describe, expect, vi } from 'vitest';
import { commands, library, preset, presets, root } from '#/fixtures';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const NULLPTR = "Checks: '-*,modernize-use-nullptr'\n";
const cmake = { createNodes, createDependencies };
const launched = (cacheVariables: Readonly<Record<string, string>>) =>
    JSON.stringify({
        version: 10,
        configurePresets: [{ name: 'default', generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}`, cacheVariables }],
        workflowPresets: [{ name: 'default', steps: [{ type: 'configure', name: 'default' }] }],
    });
const tree = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(libs/core)\n',
    'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nadd_library(fixture_core STATIC core.cpp)\n',
    'libs/core/core.cpp': 'int *none() { return 0; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('clang-tidy targets', () => {
    it.for([
        { case: 'sets a clang-tidy launcher for C++', cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' }, inferred: true },
        { case: 'sets a clang-tidy launcher for C', cacheVariables: { CMAKE_C_CLANG_TIDY: 'clang-tidy' }, inferred: true },
        { case: 'sets a clang-tidy launcher for Objective-C', cacheVariables: { CMAKE_OBJC_CLANG_TIDY: 'clang-tidy' }, inferred: true },
        { case: 'sets a clang-tidy launcher for Objective-C++', cacheVariables: { CMAKE_OBJCXX_CLANG_TIDY: 'clang-tidy' }, inferred: true },
        { case: 'sets an empty clang-tidy launcher', cacheVariables: { CMAKE_CXX_CLANG_TIDY: '' }, inferred: false },
        { case: 'sets a launcher of another tool', cacheVariables: { CMAKE_CXX_CPPLINT: 'cpplint', CMAKE_CXX_COMPILER_LAUNCHER: 'ccache' }, inferred: false },
        { case: 'sets no clang-tidy launcher', cacheVariables: {}, inferred: false },
    ])('exist only where the configure preset of a workflow $case', async ({ cacheVariables, inferred }, { workspace }) => {
        const graph = await workspace.write({ ...tree, 'CMakePresets.json': launched(cacheVariables) }).graph(cmake);

        const targets = graph.nodes['fixture_core']?.data.targets ?? {};
        expect(['check--clang-tidy' in targets, 'fix--clang-tidy' in targets]).toStrictEqual([inferred, inferred]);
    });

    it.for([
        { case: 'the file its --config-file names', launcher: 'clang-tidy;--config-file=$env{PWD}/tools/tidy.yaml', files: ['{workspaceRoot}/tools/tidy.yaml'] },
        { case: 'each .clang-tidy above or inside the member folder', launcher: 'clang-tidy', files: ['{workspaceRoot}/.clang-tidy', '{workspaceRoot}/libs/.clang-tidy', '{workspaceRoot}/libs/core/**/.clang-tidy'] },
    ])('hashes in check--clang-tidy $case', async ({ launcher, files }, { workspace }) => {
        const graph = await workspace.write({ ...tree, 'CMakePresets.json': launched({ CMAKE_CXX_CLANG_TIDY: launcher }) }).graph(cmake);

        const { inputs = [] } = graph.nodes['fixture_core']?.data.targets?.['check--clang-tidy'] ?? {};
        expect(
            inputs
                .filter(Predicate.isString)
                .filter((input) => input.startsWith('{workspaceRoot}'))
                .toSorted(),
        ).toStrictEqual(files);
    });

    it.for([
        { case: 'the first serving workflow stating a launcher', requires: [], configure: 'cmake --preset lint' },
        { case: 'a later one where that workflow disables a package the member requires', requires: ['find_package(Sdk REQUIRED)'], configure: 'cmake --preset sdk-lint' },
    ])('build the tree of $case, whatever the default of the other targets', async ({ requires, configure }, { workspace }) => {
        const tidy = { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' };
        const portable = { CMAKE_DISABLE_FIND_PACKAGE_Sdk: true };
        const stated = presets([preset('default', { cacheVariables: portable }), preset('lint', { cacheVariables: { ...portable, ...tidy } }), preset('sdk'), preset('sdk-lint', { cacheVariables: tidy })]);

        const graph = await workspace.write({ ...root('core'), ...library('core', ...requires), 'CMakePresets.json': stated }).graph(cmake);

        const [checked] = await commands(graph, 'core', 'check--clang-tidy');
        const [fixed] = await commands(graph, 'core', 'fix--clang-tidy');
        expect([checked?.startsWith(`${configure} `), fixed?.startsWith(`${configure} `), graph.nodes['core']?.data.targets?.['check--clang-tidy']?.configurations ?? {}]).toStrictEqual([true, true, {}]);
    });

    it.for([
        { case: 'a finding its launcher states as an error', launcher: 'clang-tidy;--warnings-as-errors=*', config: NULLPTR, source: 'int *none() { return 0; }\n', passes: false },
        { case: 'a finding its config file states as an error', launcher: 'clang-tidy', config: `${NULLPTR}WarningsAsErrors: '*'\n`, source: 'int *none() { return 0; }\n', passes: false },
        { case: 'a finding stated as a warning', launcher: 'clang-tidy', config: NULLPTR, source: 'int *none() { return 0; }\n', passes: true },
        { case: 'no finding', launcher: 'clang-tidy;--warnings-as-errors=*', config: NULLPTR, source: 'int *none() { return nullptr; }\n', passes: true },
    ])('decide ($passes) a unit holding $case in check--clang-tidy', async ({ launcher, config, source, passes }, { workspace }) => {
        const graph = await workspace.write({ ...tree, '.clang-tidy': config, 'libs/core/core.cpp': source, 'CMakePresets.json': launched({ CMAKE_CXX_CLANG_TIDY: launcher }) }).graph(cmake);

        const { success } = await workspace.run(graph, 'fixture_core', 'check--clang-tidy');

        expect(success).toBe(passes);
    });

    it.for([
        { case: 'as warnings', launcher: 'clang-tidy;--checks=-*,modernize-use-nullptr', config: {} },
        { case: 'as errors in its config file', launcher: 'clang-tidy', config: { '.clang-tidy': `${NULLPTR}WarningsAsErrors: '*'\n` } },
    ])('fix--clang-tidy rewrites the member source with the fixes clang-tidy exports, findings stated $case', async ({ launcher, config }, { workspace }) => {
        const graph = await workspace.write({ ...tree, ...config, 'CMakePresets.json': launched({ CMAKE_CXX_CLANG_TIDY: launcher }) }).graph(cmake);

        const { success } = await workspace.run(graph, 'fixture_core', 'fix--clang-tidy');

        expect(success).toBe(true);
        expect(readFileSync(join(workspace.root, 'libs/core/core.cpp'), 'utf-8')).toBe('int *none() { return nullptr; }\n');
    });

    it('build no other member in check--clang-tidy, a finding in one failing its own check alone', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...root('sound', 'faulty'),
                ...library('sound'),
                ...library('faulty'),
                'faulty/faulty.cpp': 'int *none() { return 0; }\n',
                'CMakePresets.json': launched({ CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=*' }),
            })
            .graph(cmake);

        const sound = await workspace.run(graph, 'sound', 'check--clang-tidy');
        const faulty = await workspace.run(graph, 'faulty', 'check--clang-tidy');

        expect([sound.success, faulty.success]).toStrictEqual([true, false]);
    });
});
