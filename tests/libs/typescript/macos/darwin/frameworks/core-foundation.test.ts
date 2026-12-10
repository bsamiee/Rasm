import { Buffer } from 'node:buffer';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { DateTime, Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const XML = Buffer.from(`<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>title</key><string>日本語 &amp; 🌱</string>
<key>measurements</key><array><integer>-257</integer><real>0.125</real><true/><false/></array>
<key>nested</key><dict><key>timestamp</key><date>1970-01-01T00:00:01Z</date>
<key>payload</key><data>AID/</data><key>empty</key><data></data></dict>
</dict></plist>`);

const BINARY = Buffer.from('62706c6973743030d4010203040508090a55666c616773556c6162656c516e577061796c6f6164a2060709086803940065006c007400610020d83edeb413fffffffffffffeff430080ff0811171d1f272a2b2c3d460000000000000101000000000000000b0000000000000000000000000000004a', 'hex');

const INTEGER_CASES = [
    { input: -9_223_372_036_854_775_808n, expected: -9_223_372_036_854_775_808n },
    { input: -9_007_199_254_740_992n, expected: -9_007_199_254_740_992n },
    { input: -9_007_199_254_740_991n, expected: -9_007_199_254_740_991 },
    { input: 0n, expected: 0 },
    { input: 9_007_199_254_740_991n, expected: 9_007_199_254_740_991 },
    { input: 9_007_199_254_740_992n, expected: 9_007_199_254_740_992n },
    { input: 9_223_372_036_854_775_807n, expected: 9_223_372_036_854_775_807n },
    { input: 9_223_372_036_854_775_808n, expected: 9_223_372_036_854_775_808n },
    { input: 18_446_744_073_709_551_615n, expected: 18_446_744_073_709_551_615n },
] as const;

const CALL = { module: 'CoreFoundationTest', method: 'readDictionary' };

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(CoreFoundation.layer)('CoreFoundation property lists', (suite) => {
    suite.effect.each(INTEGER_CASES)(
        'preserves integer $input as $expected without rounding',
        Effect.fnUntraced(function* ({ input, expected }) {
            const cf = yield* CoreFoundation;
            using stack = new DisposableStack();
            const ref = yield* Effect.fromResult(cf.createValue(input, stack));
            assertSome(cf.readValue(ref), expected);
        }),
    );

    suite.effect.each([-9_223_372_036_854_775_809n, 18_446_744_073_709_551_616n])(
        'rejects out-of-range integer %s instead of truncating it',
        Effect.fnUntraced(function* (value) {
            const cf = yield* CoreFoundation;
            using stack = new DisposableStack();
            const failure = yield* cf.createValue(value, stack).pipe(Effect.fromResult, Effect.flip);
            assert.strictEqual(failure.reason._tag, 'BadArgument');
        }),
    );

    suite.effect(
        'reads the XML property types, signed values, timestamp, Unicode, and nested containers',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            assert.deepStrictEqual(yield* cf.decodePropertyList(XML), {
                title: '日本語 & 🌱',
                measurements: [-257, 0.125, true, false],
                nested: { timestamp: DateTime.makeUnsafe(1000), payload: Buffer.from([0, 128, 255]), empty: Buffer.alloc(0) },
            });
        }),
    );

    suite.effect(
        'reads an independently produced binary plist',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            assert.deepStrictEqual(yield* cf.decodePropertyList(BINARY), { flags: [true, false], label: 'Δelta 🪴', n: -257, payload: Buffer.from([0, 128, 255]) });
        }),
    );

    suite.effect.each([
        { format: 'kCFPropertyListXMLFormat_v1_0', magic: '<?xml' },
        { format: 'kCFPropertyListBinaryFormat_v1_0', magic: 'bplist00' },
    ] as const)(
        'writes $format with a matching serialization signature and lossless contents',
        Effect.fnUntraced(function* ({ format, magic }) {
            const cf = yield* CoreFoundation;
            const value = { title: '日本語 🌱', list: [false, -19, 2.625, { empty: [] }], data: Buffer.from([128, 255, 0]), timestamp: DateTime.makeUnsafe(978_307_201_000) };
            const encoded = yield* cf.encodePropertyList(value, format);
            assert.strictEqual(encoded.subarray(0, magic.length).toString(), magic);
            assert.deepStrictEqual(yield* cf.decodePropertyList(encoded), value);
        }),
    );

    suite.effect.each([Buffer.alloc(0), Buffer.from('<plist><dict><key>unpaired</key></dict></plist>'), BINARY.subarray(0, 30)])(
        'rejects malformed or truncated plist %s as invalid data',
        Effect.fnUntraced(function* (bytes) {
            const cf = yield* CoreFoundation;
            const failure = yield* Effect.flip(cf.decodePropertyList(bytes));
            assert.strictEqual(failure.reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'remaps only specified dictionary keys and leaves unknown entries intact',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            using stack = new DisposableStack();
            const ref = yield* Effect.fromResult(cf.createValue({ code: -12, name: '東京', extra: true }, stack));
            assert.deepStrictEqual(yield* cf.readDictionary(ref, { count: 'code', label: 'name', missing: 'absent' }, CALL), { count: -12, label: '東京', extra: true });
        }),
    );

    suite.effect(
        'rejects null reference adoption and non-dictionary values',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            using stack = new DisposableStack();
            assertNone(cf.adopt(stack, 0n));
            assertNone(cf.readValue(0n));
            assert.strictEqual((yield* Effect.flip(cf.adoptOrFail(stack, 0n, CALL))).reason._tag, 'Unknown');
            const ref = yield* Effect.fromResult(cf.createValue(['text', 42], stack));
            assert.strictEqual((yield* Effect.flip(cf.readDictionary(ref, {}, CALL))).reason._tag, 'InvalidData');
            assert.strictEqual((yield* Effect.flip(cf.readDictionary(0n, {}, CALL))).reason._tag, 'InvalidData');
        }),
    );
});
