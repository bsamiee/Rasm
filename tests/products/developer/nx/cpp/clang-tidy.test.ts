import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/fixtures';

const { it } = Workspace;
const { configuredGraph, presets } = Fixtures;

// --- [CONSTANTS] -----------------------------------------------------------------------

const tree = {
    'CMakeLists.txt': 'cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\nadd_subdirectory(libs/core)\n',
    'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES CXX)\nadd_library(fixture_core STATIC core.cpp)\n',
    'libs/core/core.cpp': 'int *none() { return 0; }\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

describe.runIf(process.platform === 'darwin')('Objective-C++ diagnostics', () => {
    it('reports an NSError out parameter read in an unordered sibling argument', ({ workspace }) => {
        const source = `#import <Foundation/Foundation.h>
struct Outcome { Outcome(NSData*, NSError*); };
void use(Outcome);
void use(NSError*, NSData*, NSData*);
@interface Inspector : NSObject
- (NSData*)inspect:(NSError* const*)input;
@end
void read(NSURL* url, NSError* other, Inspector* inspector) {
    NSError* error = nil;
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:&error], error)); // diagnostic
    use(error, [NSData dataWithContentsOfURL:url options:0 error:&other], [NSData dataWithContentsOfURL:url options:0 error:&error]); // diagnostic
    use(Outcome{[NSData dataWithContentsOfURL:url options:0 error:&error], error});
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:&error], other));
    use(Outcome([inspector inspect:&error], error));
    const auto data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    use(Outcome(data, error));
}
`;
        const sdk = execFileSync(...workspace.spawned('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf-8' })).trim();
        const config = fileURLToPath(new URL('../../../../../.clang-tidy', import.meta.url));
        const result = spawnSync(...workspace.write({ 'out-error.mm': source }).spawned('clang-tidy', ['--experimental-custom-checks', `--config-file=${config}`, '--checks=-*,custom-objc-error-order', 'out-error.mm', '--', '-std=c++26', '-fobjc-arc', '-isysroot', sdk], { encoding: 'utf-8' }));
        const expected = source.split('\n').flatMap((line, index) => (line.endsWith('// diagnostic') ? [String(index + 1)] : []));
        const diagnostics = [...result.stdout.matchAll(/^.+?:(?<line>\d+):\d+: error: .+ \[custom-objc-error-order,-warnings-as-errors\]$/gmu)].map(({ groups }) => groups?.['line']);

        expect([result.status, diagnostics]).toStrictEqual([1, expected]);
    });
});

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

    it('fix rewrites the project source from the fix preset export dir without removing change description files or mutating lint', async ({ workspace }) => {
        const graph = await configuredGraph(
            workspace.write({
                ...tree,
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
                ...tree,
                'libs/core/CMakeLists.txt': 'project(fixture_core LANGUAGES C CXX)\nadd_library(fixture_core STATIC core.cpp none.c)\n',
                'libs/core/none.c': 'int *none(void) { return 0; }\n',
                'CMakePresets.json': presets({ fix: { CMAKE_CXX_CLANG_TIDY: launcher, CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes' } }),
            }),
        );
        workspace.write({
            'CMakePresets.json': presets({
                fix: {
                    CMAKE_CXX_CLANG_TIDY: launcher,
                    CMAKE_CXX_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes',
                    CMAKE_C_CLANG_TIDY: `${launcher};--extra-arg=-std=c23`,
                    CMAKE_C_CLANG_TIDY_EXPORT_FIXES_DIR: '${sourceDir}/build/fix/fixes-c',
                },
            }),
        });

        const { success } = await workspace.execute(runCmake, { graph, project: 'fixture_core', target: 'fix' });

        expect([success, readFileSync(join(workspace.root, 'libs/core/none.c'), 'utf-8')]).toStrictEqual([true, 'int *none(void) { return nullptr; }\n']);
    });
});
