import { assert, it } from '@effect/vitest';
import { Digits } from '@rasm/format/digits';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Array, Effect, Option, Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const standardSchemaFailure = SchemaIssue.makeFormatterStandardSchemaV1();
const decodeChange = Schema.decodeUnknownEffect(CharacterStyle.Partial);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'overlays a change on a style, keeping nested keys the change omits and dropping features and variations it sets to null',
    Effect.fnUntraced(function* () {
        const merged = yield* CharacterStyle.merge(CharacterStyle.make({ features: { liga: 1 }, variations: { wght: 500 }, ligatures: { common: 'no-common-ligatures' }, language: Option.some('fa') }), {
            features: { liga: null, smcp: 1 },
            variations: { wght: null, wdth: 75 },
            ligatures: { discretionary: 'discretionary-ligatures' },
            language: Option.none(),
        });
        assert.deepStrictEqual(merged, CharacterStyle.make({ features: { smcp: 1 }, variations: { wdth: 75 }, ligatures: { common: 'no-common-ligatures', discretionary: 'discretionary-ligatures' } }));
    }),
);

it.effect(
    'refuses math-auto merged over an inherited full-width transform and takes it once full-width is cleared, as CSS Text 4 text-transform allows math-auto alone',
    Effect.fnUntraced(function* () {
        const fullWidth = CharacterStyle.make({ transform: { fullWidth: true } });
        const refused = yield* Effect.flip(CharacterStyle.merge(fullWidth, { transform: { case: 'math-auto' } }));
        const cleared = yield* CharacterStyle.merge(fullWidth, { transform: { case: 'math-auto', fullWidth: false } });
        assert.deepStrictEqual(standardSchemaFailure(refused.issue).issues, [{ path: ['transform'], message: 'Expected math-auto apart from full-width and full-size-kana' }]);
        assert.deepStrictEqual(cleared.transform, { case: 'math-auto', fullWidth: false, fullSizeKana: false });
    }),
);

it.each([
    { style: {}, features: {} },
    { style: { kerning: 'none' }, features: { kern: 0, vkrn: 0 } },
    { style: { caps: 'all-small-caps', position: 'super' }, features: { c2sc: 1, smcp: 1, sups: 1 } },
    { style: { caps: 'all-petite-caps' }, features: { c2pc: 1, pcap: 1 } },
    { style: { ligatures: { common: 'no-common-ligatures', historical: 'historical-ligatures' } }, features: { liga: 0, clig: 0, hlig: 1 } },
    { style: { numeric: { figures: 'oldstyle-nums', spacing: 'tabular-nums', fractions: 'diagonal-fractions', zero: 'slashed-zero' } }, features: { onum: 1, tnum: 1, frac: 1, zero: 1 } },
    { style: { eastAsian: { variant: 'jis04', width: 'full-width', ruby: 'ruby' } }, features: { jp04: 1, fwid: 1, ruby: 1 } },
    { style: { alternates: { historical: 'historical-forms', swash: Option.some(2), styleset: [3, 12], characterVariant: [{ variant: 4, value: 2 }] } }, features: { hist: 1, swsh: 2, cswh: 2, ss03: 1, ss12: 1, cv04: 2 } },
] as const)('resolves font-variant $style to the OpenType features CSS Fonts 4 names for it', ({ style, features }) => {
    assert.deepStrictEqual(CharacterStyle.make(style).resolveFeatures(false), features);
});

it.each([
    { style: { ligatures: { common: 'common-ligatures', discretionary: 'discretionary-ligatures' } }, spaced: true, resolved: { liga: 0, clig: 0, dlig: 0, hlig: 0, calt: 0 } },
    { style: { ligatures: { common: 'common-ligatures' }, features: { liga: 1 } }, spaced: true, resolved: { liga: 1, clig: 0, dlig: 0, hlig: 0, calt: 0 } },
    { style: { caps: 'small-caps', features: { smcp: 0, onum: 1 } }, spaced: false, resolved: { smcp: 0, onum: 1 } },
] as const)('ranks letter spacing over font-variant and font-feature-settings over both, as CSS Fonts 4 feature precedence orders them, for $style with spacing $spaced', ({ style, spaced, resolved }) => {
    assert.deepStrictEqual(CharacterStyle.make(style).resolveFeatures(spaced), resolved);
});

it.each([
    { system: 'adlm', text: 'a1😀2', written: 'a\u{1E951}😀\u{1E952}', offsets: [0, 1, 3, 4, 5, 7] },
    { system: 'arab', text: '\u{1D7CF}0', written: '\u0661\u0660', offsets: [0, 0, 1, 2] },
])('writes the digits of $text in the $system numbering system and maps each UTF-16 offset onto the written text', ({ system, text, written, offsets }) => {
    const digits = CharacterStyle.make({ numberingSystem: Digits.of(system) }).formatDigits(text);
    assert.deepStrictEqual({ written: digits.text, offsets: Array.makeBy(text.length + 1, digits.offset) }, { written, offsets });
});

it.each([
    { leading: { _tag: 'Normal' }, height: 22.5 },
    { leading: { _tag: 'Auto', ratio: 1.5 }, height: 30 },
    { leading: { _tag: 'Fixed', length: 18 }, height: 18 },
    { leading: { _tag: 'Extents', ratio: 1.25 }, height: 25 },
] as const)('sets a $leading._tag line of 20px type over ascender 0.75, descender -0.25, line gap 0.125, and ink 16 above 4 below at $height', ({ leading, height }) => {
    assert.strictEqual(CharacterStyle.make({ size: 20, leading }).lineHeight({ ascender: 0.75, descender: -0.25, lineGap: 0.125 }, { ascent: 16, descent: 4 }), height);
});

it.each([
    { slope: { _tag: 'Normal' }, angle: 0 },
    { slope: { _tag: 'Italic' }, angle: 14 },
    { slope: { _tag: 'Italic', slant: Option.some('counterclockwise' as const) }, angle: -14 },
    { slope: { _tag: 'Oblique', angle: -20 }, angle: -20 },
] as const)('slants $slope._tag type by $angle degrees, clockwise positive as CSS Fonts 4 font-style reads an oblique angle', ({ slope, angle }) => {
    assert.strictEqual(CharacterStyle.make({ slope }).angle(), angle);
});

it.effect.each([
    { tag: 'EN-latn-us', canonical: 'en-Latn-US' },
    { tag: 'iw', canonical: 'he' },
])(
    'decodes the BCP 47 language tag $tag to its canonical form $canonical',
    Effect.fnUntraced(function* ({ tag, canonical }) {
        assert.deepStrictEqual(yield* decodeChange({ language: tag }), { language: Option.some(canonical) });
    }),
);

it.effect(
    'refuses a language tag BCP 47 cannot parse',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(standardSchemaFailure((yield* Effect.flip(decodeChange({ language: 'x' }))).issue).issues, [{ path: ['language'], message: 'Expected canonical BCP 47 language tag' }]);
    }),
);
