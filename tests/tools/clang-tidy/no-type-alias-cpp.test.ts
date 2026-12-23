import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Effect, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFindings = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Array(Schema.Struct({ ruleId: Schema.String, range: Schema.Struct({ start: Schema.Struct({ line: Schema.Int }) }) }))));

// --- [FIXTURES] ------------------------------------------------------------------------

const CONFIG = fileURLToPath(new URL('../../../sgconfig.yml', import.meta.url));
const RULES = fileURLToPath(new URL('../../../tools/ast-grep/rules/cpp/no-type-alias-cpp.yml', import.meta.url));
const MARKER = /\/\/ (?<ruleId>no-[\w\-]+)$/v;

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('native alias rules under the workspace scan configuration', (methods) => {
    methods.effect.each([
        {
            unit: 'macros.cpp',
            source: `namespace sdk { struct Size {}; }
using sdk::Size;
typedef sdk::Size Extent; // no-redundant-native-typedef
using value_type = sdk::Size; // no-type-alias-cpp
struct Samples { using value_type = sdk::Size; };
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
    ])(
        'reports the marked redundant names in $unit and keeps their contracts',
        Effect.fnUntraced(function* ({ unit, source }) {
            const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
            const handle = yield* spawner.spawn(ChildProcess.make('ast-grep', ['scan', '--config', CONFIG, '--rule', RULES, '--json=compact', unit], { cwd: yield* temporaryFolder({ [unit]: source }) }));
            const { status, findings } = yield* Effect.all({ status: handle.exitCode, findings: handle.stdout.pipe(Stream.decodeText, Stream.mkString, Effect.flatMap(decodeFindings)) }, { concurrency: 'unbounded' });
            const expected = source.split('\n').flatMap((line, index) => Array.fromNullishOr(MARKER.exec(line)?.groups?.['ruleId']).map((ruleId) => ({ line: index, ruleId })));

            assert.sameDeepMembers(
                findings.map(({ ruleId, range }) => ({ line: range.start.line, ruleId })),
                expected,
            );
            assert.strictEqual(status, ChildProcessSpawner.ExitCode(Math.min(expected.length, 1)));
        }),
    );
});
