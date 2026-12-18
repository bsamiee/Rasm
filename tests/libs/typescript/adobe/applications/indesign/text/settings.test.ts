import { assert, layer } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/scripting/application';
import { TextSettings } from '@rasm/indesign/text/settings';
import { Effect, Option, Record, Schema } from 'effect';
import { FakeInDesign, inDesignTestLayer } from '#/fake-indesign';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readTarget = (fields: object = {}, side = 'SINGLE_SIDED') =>
    Option.liftPredicate(
        FakeInDesign.domObject('Text', '/document[@id=8]//text[0]', {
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
            parent: FakeInDesign.domObject('Document', '/document[@id=8]', { createTOC: () => undefined, textPreferences: { smallCap: 67 } }),
            ...fields,
        }),
        InDesign.text,
    ).pipe(Option.getOrThrow);

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(inDesignTestLayer, { buildPerTest: true })('TextSettings', (it) => {
    it.effect.each([
        { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'LEFT_HAND', inside: 'end', outside: 'start' },
        { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'RIGHT_HAND', inside: 'start', outside: 'end' },
        { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'LEFT_HAND', inside: 'start', outside: 'end' },
        { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'RIGHT_HAND', inside: 'end', outside: 'start' },
    ] as const)(
        'reads alignment toward and away from the binding on a $side page of $direction text as $inside and $outside',
        Effect.fnUntraced(function* ({ direction, side, inside, outside }) {
            const toward = yield* TextSettings.read(readTarget({ paragraphDirection: direction, justification: 'TO_BINDING_SIDE' }, side));
            const away = yield* TextSettings.read(readTarget({ paragraphDirection: direction, justification: 'AWAY_FROM_BINDING_SIDE' }, side));
            assert.deepStrictEqual(
                [toward.paragraph.alignment, away.paragraph.alignment],
                [
                    { _tag: 'Aligned', side: inside },
                    { _tag: 'Aligned', side: outside },
                ],
            );
        }),
    );

    it.effect.each([
        { direction: 'LEFT_TO_RIGHT_DIRECTION', justification: 'LEFT_JUSTIFIED', singleWordJustification: 'RIGHT_ALIGN', last: 'start', single: 'end' },
        { direction: 'RIGHT_TO_LEFT_DIRECTION', justification: 'RIGHT_JUSTIFIED', singleWordJustification: 'LEFT_ALIGN', last: 'start', single: 'end' },
    ] as const)(
        'reads $justification with single words $singleWordJustification in $direction text as a last line at $last and single words at $single',
        Effect.fnUntraced(function* ({ direction, justification, singleWordJustification, last, single }) {
            const { paragraph } = yield* TextSettings.read(readTarget({ paragraphDirection: direction, justification, singleWordJustification }));
            assert.deepStrictEqual(paragraph.alignment, { _tag: 'Justified', last, single });
        }),
    );

    it.effect(
        'reads percentages and thousandths as ratios, points as points, and small caps from the document preference',
        Effect.fnUntraced(function* () {
            const { paragraph, character } = yield* TextSettings.read(readTarget());
            assert.deepStrictEqual(paragraph.spacing, { word: { min: 0.8, desired: 1.05, max: 1.25 }, letter: { min: -0.04, desired: 0, max: 0.07 }, glyph: { min: 0.95, desired: 1, max: 1.02 } });
            assert.deepStrictEqual(paragraph.space, { before: 3, after: 8 });
            assert.deepStrictEqual(character.marks, { x: -0.125, y: 0.375 });
            assert.deepStrictEqual(character.leading, { _tag: 'Auto', ratio: 1.35 });
            assert.strictEqual(character.size, 14);
            assert.strictEqual(character.smallCapScale, 0.67);
            assert.strictEqual(Option.getOrThrow(character.numberingSystem).system, 'arabext');
        }),
    );

    it.effect.each([
        { fields: { kashidas: 'KASHIDAS_OFF', paragraphKashidaWidth: 3 }, kashida: { _tag: 'None' } },
        { fields: { paragraphKashidaWidth: 0 }, kashida: { _tag: 'None' } },
        { fields: { paragraphJustification: 'NASKH_TATWEEL_JUSTIFICATION_FRAC', paragraphKashidaWidth: 1 }, kashida: { _tag: 'Tatweel', fractional: true, lower: 1, upper: 1 } },
    ] as const)(
        'reads kashida controls $fields as $kashida',
        Effect.fnUntraced(function* ({ fields, kashida }) {
            const { paragraph } = yield* TextSettings.read(readTarget(fields));
            assert.include(paragraph.kashida, kashida);
        }),
    );

    it.effect(
        'combines stylistic set bits, enumerated features and custom features, the custom value winning',
        Effect.fnUntraced(function* () {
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
    );

    it.effect.prop(
        'reads each set bit of the 20-bit stylistic set mask as its own feature',
        { mask: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 1_048_575 })) },
        Effect.fnUntraced(function* ({ mask }) {
            const { character } = yield* TextSettings.read(readTarget({ otfStylisticSets: mask }));
            assert.sameDeepMembers(
                Record.toEntries(character.features).filter(([tag]) => /^ss\d\d$/v.test(tag)),
                [...mask.toString(2).padStart(20, '0')].toReversed().flatMap((bit, index) => (bit === '1' ? [[`ss${String(index + 1).padStart(2, '0')}`, 1]] : [])),
            );
        }),
    );

    it.effect(
        'keeps the stored spelling of an equivalent enumerator when writing back what it read',
        Effect.fnUntraced(function* () {
            const target = readTarget({ paragraphJustification: 'ARABIC_JUSTIFICATION' });
            const { character, paragraph } = yield* TextSettings.read(target);
            yield* TextSettings.write(target, { character: { numberingSystem: character.numberingSystem }, paragraph: { kashida: paragraph.kashida } });
            assert.deepStrictEqual([String(target.digitsType), String(target.paragraphJustification)], ['FULL_FARSI_DIGITS', 'ARABIC_JUSTIFICATION']);
        }),
    );

    it.effect(
        'writes fractional marks, fixed leading and stylistic features to the native fields, and reads them back',
        Effect.fnUntraced(function* () {
            const target = readTarget({ otfStylisticSets: 2, opentypeFeatures: [['cv03', 1]] });
            const written = yield* TextSettings.write(target, { character: { marks: { x: 0.243, y: -0.092 }, leading: { _tag: 'Fixed', length: 19 }, features: { ss02: null, ss01: 1, ss20: 1, cv03: 5 } } });
            assert.includeMembers([...written], ['xOffsetDiacritic', 'yOffsetDiacritic', 'leading', 'otfStylisticSets', 'opentypeFeatures']);
            assert.deepStrictEqual([target.xOffsetDiacritic, target.yOffsetDiacritic, target.leading, target.otfStylisticSets, target.opentypeFeatures], [243, -92, 19, 524_289, [['cv03', 5]]]);
            const { character } = yield* TextSettings.read(target);
            assert.deepStrictEqual([character.marks, character.leading, character.features['cv03']], [{ x: 0.243, y: -0.092 }, { _tag: 'Fixed', length: 19 }, 5]);
            assert.notProperty(character.features, 'ss02');
        }),
    );

    it.effect(
        'keeps alignment toward the binding where an equivalent physical edge would also hold',
        Effect.fnUntraced(function* () {
            const target = readTarget({ justification: 'TO_BINDING_SIDE' }, 'LEFT_HAND');
            assert.deepStrictEqual(yield* TextSettings.write(target, { paragraph: { alignment: { _tag: 'Aligned', side: 'end' } } }), ['justification']);
            assert.strictEqual(String(target.justification), 'TO_BINDING_SIDE');
        }),
    );

    it.effect(
        'refuses a small cap scale on one text, as the document holds it for every text',
        Effect.fnUntraced(function* () {
            const textPreferences = { smallCap: 67 };
            const target = readTarget({ parent: FakeInDesign.domObject('Document', '/document[@id=8]', { createTOC: () => undefined, textPreferences }) });
            assert.strictEqual((yield* Effect.flip(TextSettings.write(target, { character: { smallCapScale: 0.8 } })))._tag, 'SchemaError');
            assert.strictEqual(textPreferences.smallCap, 67);
        }),
    );
});
