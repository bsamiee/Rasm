import { assert, it } from '@effect/vitest';
import { Effect, Option, Record, Schema } from 'effect';
import { Host } from '#/host';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { dom, hosted } = Host;
const { InDesign } = await import('@rasm/indesign/scripting/application');
const { TextSettings } = await import('@rasm/indesign/text/settings');

const readTarget = (fields: object = {}, side = 'SINGLE_SIDED') => {
    const target = dom('Text', '/document[@id=8]//text[0]', {
        paragraphDirection: 'LEFT_TO_RIGHT_DIRECTION',
        justification: 'LEFT_ALIGN',
        singleWordJustification: 'FULLY_JUSTIFIED',
        kashidas: 'DEFAULT_KASHIDAS',
        paragraphJustification: 'NASKH_KASHIDA_JUSTIFICATION',
        paragraphKashidaWidth: 2,
        minimumWordSpacing: 80,
        desiredWordSpacing: 105,
        maximumWordSpacing: 125,
        minimumLetterSpacing: -4,
        desiredLetterSpacing: 0,
        maximumLetterSpacing: 7,
        minimumGlyphScaling: 95,
        desiredGlyphScaling: 100,
        maximumGlyphScaling: 102,
        spaceBefore: 3,
        spaceAfter: 8,
        pointSize: 14,
        characterDirection: 'DEFAULT_DIRECTION',
        digitsType: 'FULL_FARSI_DIGITS',
        otfStylisticSets: 0,
        opentypeFeatures: [],
        otfTitling: false,
        otfContextualAlternate: true,
        otfDiscretionaryLigature: false,
        otfStylisticAlternate: false,
        otfJustificationAlternate: false,
        ligatures: true,
        otfLocale: true,
        otfFraction: false,
        otfOrdinal: false,
        otfSwash: false,
        otfHistorical: false,
        otfSlashedZero: false,
        capitalization: 'NORMAL',
        otfFigureStyle: 'DEFAULT_VALUE',
        position: 'NORMAL',
        xOffsetDiacritic: -125,
        yOffsetDiacritic: 375,
        leading: 'AUTO',
        autoLeading: 135,
        parentTextFrames: [{ toSpecifier: () => '/frame[0]', itemLayer: {}, parentPage: { side } }],
        parent: dom('Document', '/document[@id=8]', { createTOC: () => undefined, textPreferences: { smallCap: 67 } }),
        ...fields,
    });
    return Option.liftPredicate(target, InDesign.text).pipe(Option.getOrThrowWith(() => new Error('invalid text fixture')));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'LEFT_HAND', binding: 'end', fore: 'start' },
    { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'RIGHT_HAND', binding: 'start', fore: 'end' },
    { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'SINGLE_SIDED', binding: 'start', fore: 'end' },
    { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'LEFT_HAND', binding: 'start', fore: 'end' },
    { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'RIGHT_HAND', binding: 'end', fore: 'start' },
    { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'SINGLE_SIDED', binding: 'end', fore: 'start' },
] as const)('reads inside and outside alignment on $side for $direction', ({ direction, side, binding, fore }) =>
    hosted(
        Effect.gen(function* () {
            const inside = yield* TextSettings.read(readTarget({ paragraphDirection: direction, justification: 'TO_BINDING_SIDE' }, side));
            const outside = yield* TextSettings.read(readTarget({ paragraphDirection: direction, justification: 'AWAY_FROM_BINDING_SIDE' }, side));
            assert.deepStrictEqual(
                [inside.paragraph.alignment, outside.paragraph.alignment],
                [
                    { _tag: 'Aligned', side: binding },
                    { _tag: 'Aligned', side: fore },
                ],
            );
        }),
    ),
);

it.effect.each([
    { direction: 'LEFT_TO_RIGHT_DIRECTION', justification: 'LEFT_JUSTIFIED', singleWordJustification: 'RIGHT_ALIGN', last: 'start', single: 'end' },
    { direction: 'RIGHT_TO_LEFT_DIRECTION', justification: 'RIGHT_JUSTIFIED', singleWordJustification: 'LEFT_ALIGN', last: 'start', single: 'end' },
    { direction: 'RIGHT_TO_LEFT_DIRECTION', justification: 'CENTER_JUSTIFIED', singleWordJustification: 'CENTER_ALIGN', last: 'center', single: 'center' },
    { direction: 'LEFT_TO_RIGHT_DIRECTION', justification: 'FULLY_JUSTIFIED', singleWordJustification: 'FULLY_JUSTIFIED', last: 'justified', single: 'justified' },
] as const)('reads justified $justification with $singleWordJustification for single words ($direction)', ({ last, single, ...fields }) =>
    hosted(
        Effect.gen(function* () {
            const settings = yield* TextSettings.read(readTarget({ ...fields, paragraphDirection: fields.direction }));
            assert.deepStrictEqual(settings.paragraph.alignment, { _tag: 'Justified', last, single });
        }),
    ),
);

it.effect('converts distinct percentages, thousandths, point units and document small-cap preference', () =>
    hosted(
        Effect.gen(function* () {
            const { paragraph, character } = yield* TextSettings.read(readTarget());
            assert.deepStrictEqual(paragraph.spacing, { word: { min: 0.8, desired: 1.05, max: 1.25 }, letter: { min: -0.04, desired: 0, max: 0.07 }, glyph: { min: 0.95, desired: 1, max: 1.02 } });
            assert.deepStrictEqual(paragraph.space, { before: 3, after: 8 });
            assert.deepStrictEqual(character.marks, { x: -0.125, y: 0.375 });
            assert.deepStrictEqual(character.leading, { _tag: 'Auto', ratio: 1.35 });
            assert.strictEqual(character.size, 14);
            assert.strictEqual(character.smallCapScale, 0.67);
            assert.strictEqual(Option.getOrThrow(character.numberingSystem).system, 'arabext');
        }),
    ),
);

it.effect.each([
    { fields: { kashidas: 'KASHIDAS_OFF', paragraphKashidaWidth: 3 }, expected: { _tag: 'None' } },
    { fields: { paragraphKashidaWidth: 0 }, expected: { _tag: 'None' } },
    { fields: { paragraphJustification: 'NASKH_TATWEEL_JUSTIFICATION_FRAC', paragraphKashidaWidth: 1 }, expected: { _tag: 'Tatweel', fractional: true, lower: 1, upper: 1 } },
    { fields: { paragraphJustification: 'NASKH_KASHIDA_JUSTIFICATION', paragraphKashidaWidth: 3 }, expected: { _tag: 'Stretched', fractional: false, lower: 3, upper: 3 } },
] as const)('reads kashida controls $fields', ({ fields, expected }) =>
    hosted(
        Effect.gen(function* () {
            const { paragraph } = yield* TextSettings.read(readTarget(fields));
            assert.include(paragraph.kashida, expected);
        }),
    ),
);

it.effect('combines flag, enum and custom feature values with custom values taking precedence', () =>
    hosted(
        Effect.gen(function* () {
            const { character } = yield* TextSettings.read(
                readTarget({
                    otfStylisticSets: 524_289,
                    capitalization: 'CAP_TO_SMALL_CAP',
                    otfFigureStyle: 'PROPORTIONAL_OLDSTYLE',
                    position: 'OT_SUBSCRIPT',
                    opentypeFeatures: [
                        ['ss01', 0],
                        ['cv03', 8],
                        ['liga', 0],
                    ],
                }),
            );
            assert.deepStrictEqual(character.features, { ss01: 0, ss20: 1, c2sc: 1, smcp: 1, pnum: 1, onum: 1, subs: 1, titl: 0, calt: 1, dlig: 0, salt: 0, jalt: 0, liga: 0, locl: 1, frac: 0, ordn: 0, swsh: 0, hist: 0, zero: 0, cv03: 8 });
        }),
    ),
);

it.effect.prop(
    'reads every enabled bit in the 20-bit stylistic set mask independently',
    { mask: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 1_048_575 })) },
    ({ mask }) =>
        hosted(
            Effect.gen(function* () {
                const { character } = yield* TextSettings.read(readTarget({ otfStylisticSets: mask }));
                const expected = mask
                    .toString(2)
                    .padStart(20, '0')
                    .split('')
                    .reverse()
                    .flatMap((enabled, index) => (enabled === '1' ? [[`ss${String(index + 1).padStart(2, '0')}`, 1]] : []));
                assert.sameDeepMembers(
                    Record.toEntries(character.features).filter(([tag]) => /^ss\d\d$/u.test(tag)),
                    expected,
                );
            }),
        ),
    { arbitrary: { seed: 42 } },
);

it.effect('keeps equivalent native enum spellings when writing existing settings', () =>
    hosted(
        Effect.gen(function* () {
            const target = readTarget({ paragraphJustification: 'ARABIC_JUSTIFICATION' });
            const settings = yield* TextSettings.read(target);
            yield* TextSettings.write(target, { character: { numberingSystem: settings.character.numberingSystem }, paragraph: { kashida: settings.paragraph.kashida } });
            assert.strictEqual(String(target.digitsType), 'FULL_FARSI_DIGITS');
            assert.strictEqual(String(target.paragraphJustification), 'ARABIC_JUSTIFICATION');
        }),
    ),
);

it.effect('writes fractional marks, fixed leading and selected stylistic features back to native fields', () => {
    const target = readTarget({ otfStylisticSets: 2, opentypeFeatures: [['cv03', 1]] });
    return hosted(
        Effect.gen(function* () {
            const written = yield* TextSettings.write(target, { character: { marks: { x: 0.243, y: -0.092 }, leading: { _tag: 'Fixed', length: 19 }, features: { ss02: null, ss01: 1, ss20: 1, cv03: 5 } } });
            assert.includeMembers([...written], ['xOffsetDiacritic', 'yOffsetDiacritic', 'leading', 'otfStylisticSets', 'opentypeFeatures']);
            assert.deepStrictEqual([target.xOffsetDiacritic, target.yOffsetDiacritic, target.leading, target.otfStylisticSets, target.opentypeFeatures], [243, -92, 19, 524_289, [['cv03', 5]]]);
            const { character } = yield* TextSettings.read(target);
            assert.deepStrictEqual(character.marks, { x: 0.243, y: -0.092 });
            assert.deepStrictEqual(character.leading, { _tag: 'Fixed', length: 19 });
            assert.strictEqual(character.features['cv03'], 5);
            assert.notProperty(character.features, 'ss02');
        }),
    );
});

it.effect.each([
    { member: 'DEFAULT_DIGITS', system: undefined },
    { member: 'NATIVE_DIGITS', system: undefined },
    { member: 'ARABIC_DIGITS', system: 'latn' },
    { member: 'HINDI_DIGITS', system: 'arab' },
    { member: 'FARSI_DIGITS', system: 'arabext' },
    { member: 'FULL_FARSI_DIGITS', system: 'arabext' },
    { member: 'THAI_DIGITS', system: 'thai' },
    { member: 'LAO_DIGITS', system: 'laoo' },
    { member: 'DEVANAGARI_DIGITS', system: 'deva' },
    { member: 'BENGALI_DIGITS', system: 'beng' },
    { member: 'GURMUKHI_DIGITS', system: 'guru' },
    { member: 'GUJARATI_DIGITS', system: 'gujr' },
    { member: 'ORIYA_DIGITS', system: 'orya' },
    { member: 'TAMIL_DIGITS', system: 'tamldec' },
    { member: 'TELUGU_DIGITS', system: 'telu' },
    { member: 'KANNADA_DIGITS', system: 'knda' },
    { member: 'MALAYALAM_DIGITS', system: 'mlym' },
    { member: 'TIBETAN_DIGITS', system: 'tibt' },
    { member: 'KHMER_DIGITS', system: 'khmr' },
    { member: 'BURMESE_DIGITS', system: 'mymr' },
])('maps InDesign $member to the numbering system $system', ({ member, system }) =>
    hosted(
        Effect.gen(function* () {
            const { character } = yield* TextSettings.read(readTarget({ digitsType: member }));
            assert.strictEqual(
                character.numberingSystem.pipe(
                    Option.map((entry) => entry.system),
                    Option.getOrUndefined,
                ),
                system,
            );
        }),
    ),
);

it.effect('retains binding-side alignment rather than replacing it with an equivalent physical edge', () => {
    const target = readTarget({ justification: 'TO_BINDING_SIDE' }, 'LEFT_HAND');
    return hosted(
        Effect.gen(function* () {
            assert.deepStrictEqual(yield* TextSettings.write(target, { paragraph: { alignment: { _tag: 'Aligned', side: 'end' } } }), ['justification']);
            assert.strictEqual(String(target.justification), 'TO_BINDING_SIDE');
        }),
    );
});

it.effect('rejects a per-text change to the document-wide small-cap scale', () => {
    const textPreferences = { smallCap: 67 };
    const target = readTarget({ parent: dom('Document', '/document[@id=8]', { createTOC: () => undefined, textPreferences }) });
    return hosted(
        Effect.gen(function* () {
            assert.strictEqual((yield* Effect.flip(TextSettings.write(target, { character: { smallCapScale: 0.8 } })))._tag, 'SchemaError');
            assert.strictEqual(textPreferences.smallCap, 67);
        }),
    );
});
