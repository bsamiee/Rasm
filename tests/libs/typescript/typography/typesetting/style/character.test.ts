import { assert, it } from '@effect/vitest';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'merges features and variations and resolves OpenType feature tags',
    Effect.fnUntraced(function* () {
        const merged = yield* CharacterStyle.merge(CharacterStyle.make({ features: { liga: 1 }, variations: { wght: 500 } }), {
            features: { liga: null, smcp: 1 },
            variations: { wght: null },
            ligatures: { discretionary: 'discretionary-ligatures' },
            alternates: { styleset: [1], characterVariant: [{ variant: 2, value: 1 }] },
        });
        const resolved = merged.resolveFeatures(false);
        assert.strictEqual(resolved['smcp'], 1);
        assert.strictEqual(resolved['dlig'], 1);
        assert.strictEqual(resolved['ss01'], 1);
        assert.strictEqual(resolved['cv02'], 1);
        assert.isUndefined(resolved['liga']);
        assert.isUndefined(merged.variations['wght']);
    }),
);

it.each([
    { fullWidth: true, fullSizeKana: false },
    { fullWidth: false, fullSizeKana: true },
])('rejects either width or kana transform combined with math-auto (%j)', (transform) => {
    const decode = Schema.decodeUnknownResult(CharacterStyle.fields.transform);
    assert.isTrue(Result.isSuccess(decode({ case: 'uppercase', ...transform })));
    assert.isTrue(Result.isSuccess(decode({ case: 'math-auto', fullWidth: false, fullSizeKana: false })));
    assert.isTrue(Result.isFailure(decode({ case: 'math-auto', ...transform })));
});
