import { Workspace } from '@rasm/testing-nx/workspace';
import { Predicate } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/configured-graph';

const { it } = Workspace;
const { configuredGraph, presets } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const tree = { 'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(libs/core)\n', 'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nadd_library(fixture_core STATIC core.cpp)\n', 'libs/core/core.cpp': 'int *none() { return 0; }\n' };

// --- [OPERATIONS] ----------------------------------------------------------------------

describe('clang-tidy targets', () => {
    it.for([
        { case: 'sets a clang-tidy launcher without export fixes dir', cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy' }, expected: [false, true, false] },
        { case: 'sets a clang-tidy launcher with export fixes dir', cacheVariables: { CMAKE_CXX_CLANG_TIDY: 'clang-tidy', CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/default/fixes' }, expected: [false, false, true] },
        { case: 'sets no clang-tidy launcher', cacheVariables: {}, expected: [true, false, false] },
    ])('infers [build, check, fix] where the configure preset $case', async ({ cacheVariables, expected }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: cacheVariables }) }));

        const inferred = graph.nodes['fixture_core']?.data.targets ?? {};

        expect(['build' in inferred, 'check' in inferred, 'fix' in inferred]).toStrictEqual(expected);
    });

    it.for([
        { case: 'file its --config-file names via ${sourceDir}', launcher: 'clang-tidy;--config-file=${sourceDir}/tools/tidy.yaml', files: ['{workspaceRoot}/tools/tidy.yaml'] },
        { case: 'relative --config-file path resolved against build folder', launcher: 'clang-tidy;--config-file=../../tools/tidy.yaml', files: ['{workspaceRoot}/tools/tidy.yaml'] },
        { case: 'each .clang-tidy above or inside project folder', launcher: 'clang-tidy', files: ['{workspaceRoot}/.clang-tidy', '{workspaceRoot}/libs/.clang-tidy', '{workspaceRoot}/libs/core/**/.clang-tidy'] },
    ])('hashes in check $case', async ({ launcher, files }, { workspace }) => {
        const graph = await configuredGraph(workspace.write({ ...tree, 'CMakePresets.json': presets({ default: { CMAKE_CXX_CLANG_TIDY: launcher } }) }));

        const { inputs = [] } = graph.nodes['fixture_core']?.data.targets?.['check'] ?? {};

        expect(
            inputs
                .filter(Predicate.isString)
                .filter((input) => input.endsWith('tidy.yaml') || input.endsWith('.clang-tidy'))
                .toSorted(),
        ).toStrictEqual(files);
    });
});
