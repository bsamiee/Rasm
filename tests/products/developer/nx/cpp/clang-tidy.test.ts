import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Predicate, Schema } from 'effect';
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

describe('custom Clang-tidy diagnostics', () => {
    it.for(
        [
            {
                rule: 'value-alias',
                unit: 'alias.cpp',
                source: `enum class Mode { leading, trailing };
constexpr Mode selected = Mode::leading; // diagnostic
constexpr Mode same = selected; // diagnostic
constexpr auto ordinal = static_cast<int>(same);
constexpr long widened = ordinal;
constexpr int stored = ordinal;
const int* address() { return &stored; }
inline constexpr auto exported = selected;

struct Record { int value; };
constexpr Record seed{3};
constexpr auto copied = seed;
constexpr auto value = seed.value;
int f(int& raw, const int& immutable, Record& record) {
    auto& forwarded = raw; // diagnostic
    const auto& same_view = immutable; // diagnostic
    const auto& readonly_view = raw;
    auto snapshot = raw;
    auto& projection = record.value;
    auto& [projected] = record;
    return forwarded + same_view + readonly_view + snapshot + projection + projected;
}
`,
            },
            {
                rule: 'objc-error-order',
                unit: 'out-error.mm',
                source: `#import <Foundation/Foundation.h>
struct Outcome { Outcome(NSData*, NSError*); };
void use(Outcome);
void use(NSError*, NSData*, NSData*);
NSError* __autoreleasing* replacement(NSError* const*);
@interface Inspector : NSObject
- (NSData*)inspect:(NSError* const*)input;
- (NSData*)inspectValue:(NSError*)input;
@end
void read(NSURL* url, NSError* other, Inspector* inspector) {
    NSError* error = nil;
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:&error], error)); // diagnostic
    use(error, [NSData dataWithContentsOfURL:url options:0 error:&other], [NSData dataWithContentsOfURL:url options:0 error:&error]); // diagnostic
    use(Outcome{[NSData dataWithContentsOfURL:url options:0 error:&error], error});
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:&error], other));
    use(Outcome([inspector inspect:&error], error));
    use(Outcome([inspector inspectValue:*(&error)], error));
    use(Outcome([NSData dataWithContentsOfURL:url options:0 error:replacement(&error)], error));
    const auto data = [NSData dataWithContentsOfURL:url options:0 error:&error];
    use(Outcome(data, error));
}
`,
            },
            {
                rule: 'sdk-enum-cast',
                unit: 'thermal-state.mm',
                source: `#import <Foundation/NSProcessInfo.h>
#include <algorithm>
#include <bit>
#include <cstdint>
#include <utility>
enum class Pressure : NSInteger { normal, active, constrained, critical };
enum class Internal : std::uint8_t { quiet, loud };
auto direct(NSProcessInfoThermalState state) { return static_cast<Pressure>(state); } // diagnostic
auto functional(NSProcessInfoThermalState state) { return Pressure(state); } // diagnostic
auto untyped(NSProcessInfoThermalState state) { return static_cast<Pressure>(static_cast<NSInteger>(state)); } // diagnostic
auto clamped(NSProcessInfo* process) {
    return static_cast<Pressure>(std::clamp<NSInteger>(process.thermalState, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical)); // diagnostic
}
auto converted(NSProcessInfoThermalState state) { return static_cast<Pressure>(std::to_underlying(state)); } // diagnostic
auto copied(NSProcessInfoThermalState state) { return std::bit_cast<Pressure>(state); } // diagnostic
auto decode(NSInteger value) { return static_cast<Pressure>(value); }
auto wire(NSInteger value) { return std::bit_cast<Pressure>(value); }
auto clamp_wire(NSInteger value) { return static_cast<Pressure>(std::clamp<NSInteger>(value, NSProcessInfoThermalStateNominal, NSProcessInfoThermalStateCritical)); }
auto bridge_bits(Internal value) { return static_cast<Pressure>(value); }
auto switch_state(NSProcessInfoThermalState state) { return static_cast<Pressure>(static_cast<bool>(state)); }
auto keep(NSProcessInfoThermalState value) { return static_cast<NSProcessInfoThermalState>(value); }
auto honest(NSProcessInfoThermalState state) {
    return state == NSProcessInfoThermalStateFair ? Pressure::active : Pressure::normal;
}
`,
            },
            {
                rule: 'dangling-member-projection',
                unit: 'projection.cpp',
                source: `#include <array>
#include <functional>
#include <ranges>
struct Row { int count; };
auto make(int count) -> Row { return {count}; }
auto keep(Row& row) -> Row& { return row; }
auto from_value() { return std::views::iota(0, 4) | std::views::transform(make) | std::views::transform(&Row::count); } // diagnostic
auto from_lambda() { return std::views::iota(0, 4) | std::views::transform([](int count) { return Row{count}; }) | std::views::transform(&Row::count); } // diagnostic
auto direct() { return std::views::transform(std::views::transform(std::views::iota(0, 4), make), &Row::count); } // diagnostic
auto from_reference(std::array<Row, 4>& rows) { return rows | std::views::transform(keep) | std::views::transform(&Row::count); }
auto from_wrapper(std::array<Row, 4>& rows) { return rows | std::views::transform([](Row& row) { return std::ref(row); }) | std::views::transform(&Row::count); }
auto projecting_value() { return std::views::iota(0, 4) | std::views::transform(make) | std::views::transform([](Row row) { return row.count; }); }
`,
            },
        ].filter(({ unit }) => !unit.endsWith('.mm') || process.platform === 'darwin'),
    )('reports only the failing $rule cases', ({ rule, unit, source }, { workspace }) => {
        const sdk = unit.endsWith('.mm') ? ['-fobjc-arc', '-isysroot', execFileSync(...workspace.spawned('xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { encoding: 'utf-8' })).trim()] : [];
        const config = fileURLToPath(new URL('../../../../../.clang-tidy', import.meta.url));
        const result = spawnSync(...workspace.write({ [unit]: source }).spawned('clang-tidy', ['--experimental-custom-checks', `--config-file=${config}`, `--checks=-*,custom-${rule}`, unit, '--', '-std=c++26', ...sdk], { encoding: 'utf-8' }));
        const expected = source.split('\n').flatMap((line, index) => (line.endsWith('// diagnostic') ? [String(index + 1)] : []));
        const diagnostics = [...result.stdout.matchAll(/^.+?:(?<line>\d+):\d+: error: .+ \[(?<check>[^\]]+)\]$/gmu)].map(({ groups }) => [groups?.['line'], groups?.['check']]);

        expect([result.status, diagnostics]).toStrictEqual([1, expected.map((line) => [line, `custom-${rule},-warnings-as-errors`])]);
    });
});

describe('authored native aliases', () => {
    it.for([
        {
            unit: 'calls.cpp',
            source: `namespace sdk { struct Size {}; }
namespace short_name = sdk; // no-type-alias-cpp
template<class T> using Forwarded = T; // no-type-alias-cpp
struct Unused { using value_type = int; }; // no-type-alias-cpp
struct Cursor {
    using value_type = int;
    int& operator*();
    Cursor& operator++();
};
using sdk::Size;
typedef sdk::Size Extent; // no-redundant-native-typedef
typedef struct { int payload; } Created;
typedef struct Opaque Opaque;
#define RELAY sdk::Size // no-type-alias-cpp
#define DEFINE_ALIAS(Name) using Name = sdk::Size // no-type-alias-cpp
#define FEATURE_GROUP (1 << 2)
`,
        },
        {
            unit: 'classes.m',
            source: `#import <Foundation/NSObject.h>
@compatibility_alias NewName NSObject; // no-type-alias-cpp
typedef NSObject* Reference; // no-redundant-native-typedef
`,
        },
        {
            unit: 'lookup.metal',
            source: `#include <metal_stdlib>
using Pixel = metal::float4; // no-type-alias-cpp
typedef metal::float4 Texel; // no-redundant-native-typedef
`,
        },
        {
            unit: 'wire.h',
            source: `#include <stdint.h>
typedef uint32_t NativeOrdinal;
typedef struct SignedRecord { NativeOrdinal ordinal; } SignedRecord;
typedef void (*Received)(const SignedRecord*);
`,
        },
    ])('distinguishes redundant names from their contracts in $unit', ({ unit, source }, { workspace }) => {
        const config = fileURLToPath(new URL('../../../../../sgconfig.yml', import.meta.url));
        const rule = fileURLToPath(new URL('../../../../../tools/ast-grep/rules/cpp/syntax/no-type-alias-cpp.yml', import.meta.url));
        const read = Schema.decodeSync(Schema.fromJsonString(Schema.Array(Schema.Struct({ ruleId: Schema.String, range: Schema.Struct({ start: Schema.Struct({ line: Schema.Int }) }) }))));
        const result = spawnSync(...workspace.write({ [unit]: source }).spawned('ast-grep', ['scan', '--config', config, '--rule', rule, '--json=compact', unit], { encoding: 'utf-8' }));
        const expected = source.split('\n').flatMap((line, index) => {
            const ruleId = /\/\/ (?<ruleId>no-[\w-]+)$/u.exec(line)?.groups?.['ruleId'];
            return ruleId === undefined ? [] : [`${index}:${ruleId}`];
        });
        const findings = read(result.stdout).map(({ range, ruleId }) => `${range.start.line}:${ruleId}`);

        expect([result.status, findings.toSorted()]).toStrictEqual([expected.length === 0 ? 0 : 1, expected.toSorted()]);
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
