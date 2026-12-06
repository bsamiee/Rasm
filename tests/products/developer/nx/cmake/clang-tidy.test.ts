import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execute } from '@rasm/nx-cmake/executors/clang-tidy';
import { it } from '@rasm/testing/nx';
import { Predicate } from 'effect';
import { describe, expect } from 'vitest';
import { configuredGraph, presets } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const tree = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(libs/core)\n',
    'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nadd_library(fixture_core STATIC core.cpp)\n',
    'libs/core/core.cpp': 'int *none() { return 0; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('clang-tidy targets', () => {
    it.for([
        { case: 'sets a clang-tidy launcher', cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' }, inferred: true },
        { case: 'sets no clang-tidy launcher', cacheVariables: {}, inferred: false },
    ])('exist only where the configure preset of a workflow $case', async ({ cacheVariables, inferred }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: cacheVariables }) }));

        const targets = graph.nodes['fixture_core']?.data.targets ?? {};

        expect(['check--clang-tidy' in targets, 'fix--clang-tidy' in targets]).toStrictEqual([inferred, inferred]);
    });

    it.for([
        { case: 'the file its --config-file names', launcher: 'clang-tidy;--config-file=${sourceDir}/tools/tidy.yaml', files: ['{workspaceRoot}/tools/tidy.yaml'] },
        { case: 'each .clang-tidy above or inside the project folder', launcher: 'clang-tidy', files: ['{workspaceRoot}/.clang-tidy', '{workspaceRoot}/libs/.clang-tidy', '{workspaceRoot}/libs/core/**/.clang-tidy'] },
    ])('hashes in check--clang-tidy $case', async ({ launcher, files }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_CXX_CLANG_TIDY: launcher } }) }));

        const { inputs = [] } = graph.nodes['fixture_core']?.data.targets?.['check--clang-tidy'] ?? {};

        expect(
            inputs
                .filter(Predicate.isString)
                .filter((input) => input.endsWith('tidy.yaml') || input.endsWith('.clang-tidy'))
                .toSorted(),
        ).toStrictEqual(files);
    });

    it('fix--clang-tidy rewrites the project source with the fixes clang-tidy exports, leaving the tree of its preset as configured', async ({ workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=*' } }) }));

        const { success } = await workspace.execute(execute, graph, 'fixture_core', 'fix--clang-tidy');

        expect([success, readFileSync(join(workspace.root, 'libs/core/core.cpp'), 'utf-8'), readFileSync(join(workspace.root, 'build/default/CMakeCache.txt'), 'utf-8').includes('EXPORT_FIXES_DIR')]).toStrictEqual([true, 'int *none() { return nullptr; }\n', false]);
    });

    it('fix--clang-tidy applies the fixes of a language whose launcher the preset gains after the graph was read', async ({ workspace }) => {
        const launcher = 'clang-tidy;--checks=-*,modernize-use-nullptr;--warnings-as-errors=*';
        const graph = await configuredGraph(
            workspace.write({ ...tree, 'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES C CXX)\nadd_library(fixture_core STATIC core.cpp none.c)\n', 'libs/core/none.c': 'int *none(void) { return 0; }\n', 'CMakePresets.json': presets({ default: { CMAKE_CXX_CLANG_TIDY: launcher } }) }),
        );
        workspace.write({ 'CMakePresets.json': presets({ default: { CMAKE_CXX_CLANG_TIDY: launcher, CMAKE_C_CLANG_TIDY: `${launcher};--extra-arg=-std=c23` } }) });

        const { success } = await workspace.execute(execute, graph, 'fixture_core', 'fix--clang-tidy');

        expect([success, readFileSync(join(workspace.root, 'libs/core/none.c'), 'utf-8')]).toStrictEqual([true, 'int *none(void) { return nullptr; }\n']);
    });
});
