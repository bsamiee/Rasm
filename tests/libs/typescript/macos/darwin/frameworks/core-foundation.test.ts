import { Buffer } from 'node:buffer';
import { execFileSync } from 'node:child_process';
import { assert, layer } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { DateTime, Effect, Layer } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const XML = Buffer.from(`<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>title</key><string>日本語 &amp; 🌱</string>
<key>measurements</key><array><integer>-257</integer><real>0.125</real><true/><false/></array>
<key>nested</key><dict><key>timestamp</key><date>1970-01-01T00:00:01Z</date>
<key>payload</key><data>AID/</data><key>empty</key><data></data></dict>
</dict></plist>`);

const CALL = { module: 'CoreFoundation', method: 'readDictionary' };

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(CoreFoundation, CoreFoundation.make).pipe(Layer.provide(Layer.effect(Ffi, Ffi.make))))('CoreFoundation', (suite) => {
    suite.effect.each([
        { input: -9_223_372_036_854_775_808n, expected: -9_223_372_036_854_775_808n },
        { input: -9_007_199_254_740_992n, expected: -9_007_199_254_740_992n },
        { input: -9_007_199_254_740_991n, expected: -9_007_199_254_740_991 },
        { input: 9_007_199_254_740_991n, expected: 9_007_199_254_740_991 },
        { input: 9_007_199_254_740_992n, expected: 9_007_199_254_740_992n },
        { input: 9_223_372_036_854_775_807n, expected: 9_223_372_036_854_775_807n },
        { input: 9_223_372_036_854_775_808n, expected: 9_223_372_036_854_775_808n },
        { input: 18_446_744_073_709_551_615n, expected: 18_446_744_073_709_551_615n },
    ])(
        'reads integer $input back as $expected without rounding',
        Effect.fnUntraced(function* ({ input, expected }) {
            const cf = yield* CoreFoundation;
            const stack = yield* Ffi.scopedStack;
            const ref = yield* Effect.fromResult(cf.createValue(input, stack));
            assertSome(cf.readValue(ref), expected);
        }),
    );

    suite.effect.each([-9_223_372_036_854_775_809n, 18_446_744_073_709_551_616n])(
        'refuses integer %s outside 64 bits instead of truncating it',
        Effect.fnUntraced(function* (value) {
            const cf = yield* CoreFoundation;
            const stack = yield* Ffi.scopedStack;
            const failure = yield* cf.createValue(value, stack).pipe(Effect.fromResult, Effect.flip);
            assert.include(failure.reason, { _tag: 'BadArgument', method: 'createValue' });
        }),
    );

    suite.effect(
        'decodes every XML property list type',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            assert.deepStrictEqual(yield* cf.decodePropertyList(XML), { title: '日本語 & 🌱', measurements: [-257, 0.125, true, false], nested: { timestamp: DateTime.makeUnsafe(1000), payload: Buffer.from([0, 128, 255]), empty: Buffer.alloc(0) } });
        }),
    );

    suite.effect.each([
        { format: 'kCFPropertyListBinaryFormat_v1_0', signature: 'bplist00' },
        { format: 'kCFPropertyListXMLFormat_v1_0', signature: '<?xml' },
    ] as const)(
        'writes $format that plutil reads as a property list',
        Effect.fnUntraced(function* ({ format, signature }) {
            const cf = yield* CoreFoundation;
            const value = { title: '日本語 🌱', list: [false, -19, 2.625, { empty: [] }], data: Buffer.from([128, 255, 0]), timestamp: DateTime.makeUnsafe(978_307_201_000) };
            const encoded = yield* cf.encodePropertyList(value, format);
            assert.strictEqual(encoded.subarray(0, signature.length).toString(), signature);
            const title = yield* Effect.sync(() => execFileSync('/usr/bin/plutil', ['-extract', 'title', 'raw', '-n', '--', '-'], { input: encoded, encoding: 'utf-8' }));
            assert.strictEqual(title, value.title);
            assert.deepStrictEqual(yield* cf.decodePropertyList(encoded), value);
        }),
    );

    suite.effect.each([
        { name: 'empty bytes', bytes: Buffer.alloc(0) },
        { name: 'a key without a value', bytes: Buffer.from('<plist><dict><key>unpaired</key></dict></plist>') },
    ])(
        'refuses a property list of $name as InvalidData',
        Effect.fnUntraced(function* ({ bytes }) {
            const cf = yield* CoreFoundation;
            assert.strictEqual((yield* Effect.flip(cf.decodePropertyList(bytes))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'renames the dictionary keys it is given and keeps the others',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            const stack = yield* Ffi.scopedStack;
            const dict = yield* Effect.fromResult(cf.createValue({ code: -12, name: '東京', extra: true }, stack));
            assert.deepStrictEqual(yield* cf.readDictionary(dict, { count: 'code', label: 'name', missing: 'absent' }, CALL), { count: -12, label: '東京', extra: true });
        }),
    );

    suite.effect(
        'takes no value from a null reference',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            const stack = yield* Ffi.scopedStack;
            assertNone(cf.adopt(stack, 0n));
            assertNone(cf.readValue(0n));
            assert.strictEqual((yield* Effect.flip(cf.adoptOrFail(stack, 0n, CALL))).reason._tag, 'Unknown');
            assert.strictEqual((yield* Effect.flip(cf.readDictionary(0n, {}, CALL))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'refuses to read an array as a dictionary',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            const stack = yield* Ffi.scopedStack;
            const array = yield* Effect.fromResult(cf.createValue(['text', 42], stack));
            assert.strictEqual((yield* Effect.flip(cf.readDictionary(array, {}, CALL))).reason._tag, 'InvalidData');
        }),
    );
});
