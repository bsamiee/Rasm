import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { IccProfile } from '@rasm/color/icc/profile';
import { spaces } from 'colorjs.io/fn';
import { Effect, ErrorReporter, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const synthesize = Effect.suspend(() => {
    const { source } = Result.getOrThrow(IccProfile.synthesize(spaces.P3, { description: 'Display P3' }));
    return Schema.decodeUnknownEffect(IccProfile.fields.source.cases.Bytes)(source).pipe(Effect.map(({ bytes }) => bytes));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(IccProfile, () => {
    it.effect(
        'writes a version 2.4 profile under the ICC signature',
        Effect.fnUntraced(function* () {
            const bytes = yield* synthesize;
            const header = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
            assert.deepStrictEqual([header.getUint32(0), header.getUint32(8), header.getUint32(36)], [bytes.byteLength, 0x02_40_00_00, 0x61_63_73_70]);
        }),
    );

    it.effect(
        'describes decoded bytes and recognizes their color space',
        Effect.fnUntraced(function* () {
            const decoded = yield* Effect.fromResult(IccProfile.decode(yield* synthesize));
            assertSome(decoded.description, 'Display P3');
            assertSome(decoded.space, spaces.P3);
            assert.deepStrictEqual([decoded.version.major, decoded.header], [2, { profileClass: 'mntr', dataSpace: 'RGB', pcs: 'XYZ' }]);
        }),
    );

    it.effect(
        'finds a profile inside other bytes',
        Effect.fnUntraced(function* () {
            const extracted = yield* Effect.fromResult(IccProfile.extract(Uint8Array.from([0x41, 0x43, 0x53, 0x50, 0x61, 0x63, 0x73, 0x70, ...(yield* synthesize), 1, 2, 3])));
            assertSome(extracted.space, spaces.P3);
            assertSome(extracted.description, 'Display P3');
        }),
    );

    it('recognizes the color space of the builtin sRGB profile', () => {
        const srgb = Result.getOrThrow(IccProfile.builtin('*sRGB'));
        assert.strictEqual(srgb.header.dataSpace, 'RGB');
        assertSome(srgb.space, spaces.sRGB);
    });

    it.each([
        { name: 'bytes shorter than a header', run: () => IccProfile.decode(new Uint8Array(16)) },
        { name: 'no bytes', run: () => IccProfile.decode(new Uint8Array(0)) },
        { name: 'a container without a profile', run: () => IccProfile.extract(Uint8Array.of(1, 2, 3, 4)) },
    ])('warns of $name', ({ run }) => {
        const error = run().pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error[ErrorReporter.severity]], ['Profile', 'Warn']);
    });
});
