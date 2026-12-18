import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Array, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AST_GREP_CONFIG = fileURLToPath(new URL('../../../sgconfig.yml', import.meta.url));
const ALIAS_RULE = fileURLToPath(new URL('../../../tools/ast-grep/rules/cpp/no-type-alias-cpp.yml', import.meta.url));
const readAstGrep = Schema.decodeSync(Schema.fromJsonString(Schema.Array(Schema.Struct({ ruleId: Schema.String, range: Schema.Struct({ start: Schema.Struct({ line: Schema.Int }) }) }))));

const withUnit = <T>(unit: string, source: string, run: (cwd: string) => T): T => {
    const root = mkdtempSync(join(tmpdir(), 'clang-tidy-'));
    const path = join(root, unit);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, source);
    try {
        return run(root);
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
};

const expectedStatus = (expected: readonly unknown[]) => Math.min(expected.length, 1);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('authored native aliases', () => {
    it.for([
        {
            unit: 'calls.cpp',
            source: `namespace sdk { struct Size {}; }
namespace short_name = sdk; // no-type-alias-cpp
template<class T> using Forwarded = T; // no-type-alias-cpp
struct Unused { using Payload = int; }; // no-type-alias-cpp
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
    ])('distinguishes redundant names from their contracts in $unit', ({ unit, source }) => {
        const result = withUnit(unit, source, (cwd) => spawnSync('ast-grep', ['scan', '--config', AST_GREP_CONFIG, '--rule', ALIAS_RULE, '--json=compact', unit], { cwd, encoding: 'utf-8' }));
        const expected = source.split('\n').flatMap((line, index) => Array.fromNullishOr(/\/\/ (?<ruleId>no-[\w\-]+)$/v.exec(line)?.groups?.['ruleId']).map((ruleId) => `${index}:${ruleId}`));
        const findings = readAstGrep(result.stdout).map(({ range, ruleId }) => `${range.start.line}:${ruleId}`);

        expect([result.status, findings.toSorted()]).toStrictEqual([expectedStatus(expected), expected.toSorted()]);
    });
});
