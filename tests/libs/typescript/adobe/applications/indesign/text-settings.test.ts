import { assert } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/application';
import { InDesignText } from '@rasm/indesign/text';
import { Effect, Option, Record, Schema } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [FIXTURES] ------------------------------------------------------------------------

const sampleText = (fields: object = {}, side = 'SINGLE_SIDED') =>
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
        InDesign.is.Text,
    ).pipe(
        Option.map((text) => new InDesignText({ text })),
        Option.getOrThrow,
    );

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('InDesignText settings', (it) => {
    // --- [READING]

    it.effect.each([
        { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'LEFT_HAND', inside: 'end', outside: 'start' },
        { direction: 'LEFT_TO_RIGHT_DIRECTION', side: 'RIGHT_HAND', inside: 'start', outside: 'end' },
        { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'LEFT_HAND', inside: 'start', outside: 'end' },
        { direction: 'RIGHT_TO_LEFT_DIRECTION', side: 'RIGHT_HAND', inside: 'end', outside: 'start' },
    ] as const)(
        'reads alignment toward and away from the binding on a $side page of $direction text as $inside and $outside',
        Effect.fnUntraced(function* ({ direction, side, inside, outside }) {
            const toward = yield* sampleText({ paragraphDirection: direction, justification: 'TO_BINDING_SIDE' }, side).settings();
            const away = yield* sampleText({ paragraphDirection: direction, justification: 'AWAY_FROM_BINDING_SIDE' }, side).settings();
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
            const { paragraph } = yield* sampleText({ paragraphDirection: direction, justification, singleWordJustification }).settings();
            assert.deepStrictEqual(paragraph.alignment, { _tag: 'Justified', last, single });
        }),
    );

    it.effect(
        'reads percentages and thousandths as ratios, points as points, and small caps from the document preference',
        Effect.fnUntraced(function* () {
            const { paragraph, character } = yield* sampleText().settings();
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
            const { paragraph } = yield* sampleText(fields).settings();
            assert.include(paragraph.kashida, kashida);
        }),
    );

    it.effect(
        'combines stylistic set bits, enumerated features and custom features, the custom value winning',
        Effect.fnUntraced(function* () {
            const { character } = yield* sampleText({
                otfStylisticSets: 524_289,
                capitalization: 'CAP_TO_SMALL_CAP',
                otfFigureStyle: 'PROPORTIONAL_OLDSTYLE',
                position: 'OT_SUBSCRIPT',
                opentypeFeatures: [
                    ['ss01', 0],
                    ['cv03', 8],
                    ['liga', 0],
                ],
            }).settings();
            assert.include(character.features, { ss01: 0, ss20: 1, c2sc: 1, smcp: 1, pnum: 1, onum: 1, subs: 1, liga: 0, cv03: 8 });
        }),
    );

    it.effect.prop(
        'reads each set bit of the 20-bit stylistic set mask as its own feature',
        { mask: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 1_048_575 })) },
        Effect.fnUntraced(function* ({ mask }) {
            const { character } = yield* sampleText({ otfStylisticSets: mask }).settings();
            assert.sameDeepMembers(
                Record.toEntries(character.features).filter(([tag]) => /^ss\d\d$/v.test(tag)),
                [...mask.toString(2).padStart(20, '0')].toReversed().flatMap((bit, index) => (bit === '1' ? [[`ss${String(index + 1).padStart(2, '0')}`, 1]] : [])),
            );
        }),
    );

    // --- [WRITING]

    it.effect(
        'keeps the stored spelling of an equivalent enumerator when writing back what it read',
        Effect.fnUntraced(function* () {
            const target = sampleText({ paragraphJustification: 'ARABIC_JUSTIFICATION' });
            const { character, paragraph } = yield* target.settings();
            yield* target.change({ character: { numberingSystem: character.numberingSystem }, paragraph: { kashida: paragraph.kashida } });
            assert.deepStrictEqual([String(target.text.digitsType), String(target.text.paragraphJustification)], ['FULL_FARSI_DIGITS', 'ARABIC_JUSTIFICATION']);
        }),
    );

    it.effect(
        'writes fractional marks, fixed leading and stylistic features to the native fields, and reads them back',
        Effect.fnUntraced(function* () {
            const target = sampleText({ otfStylisticSets: 2, opentypeFeatures: [['cv03', 1]] });
            const { character } = yield* target.change({ character: { marks: { x: 0.243, y: -0.092 }, leading: { _tag: 'Fixed', length: 19 }, features: { ss02: null, ss01: 1, ss20: 1, cv03: 5 } } });
            assert.deepInclude<object>(target.text, { xOffsetDiacritic: 243, yOffsetDiacritic: -92, leading: 19, otfStylisticSets: 524_289, opentypeFeatures: [['cv03', 5]] });
            assert.deepStrictEqual([character.marks, character.leading, character.features['cv03']], [{ x: 0.243, y: -0.092 }, { _tag: 'Fixed', length: 19 }, 5]);
            assert.notProperty(character.features, 'ss02');
        }),
    );

    it.effect(
        'writes a position and a letter case beside features of the same host members, and refuses a case the host lacks',
        Effect.fnUntraced(function* () {
            const target = sampleText({ capitalization: 'SMALL_CAPS' });
            const { character } = yield* target.change({ character: { position: 'sub', transform: { case: 'uppercase' } } });
            assert.deepInclude<object>(target.text, { opentypeFeatures: [['smcp', 1]] });
            assert.deepStrictEqual([String(target.text.position), String(target.text.capitalization)], ['SUBSCRIPT', 'ALL_CAPS']);
            assert.deepStrictEqual([character.position, character.transform.case, character.features['smcp']], ['sub', 'uppercase', 1]);
            assert.strictEqual((yield* Effect.flip(target.change({ character: { transform: { case: 'capitalize' } } })))._tag, 'SchemaError');
            assert.strictEqual(String(target.text.capitalization), 'ALL_CAPS');
        }),
    );

    it.effect(
        'keeps alignment toward the binding where an equivalent physical edge would also hold',
        Effect.fnUntraced(function* () {
            const target = sampleText({ justification: 'TO_BINDING_SIDE' }, 'LEFT_HAND');
            yield* target.change({ paragraph: { alignment: { _tag: 'Aligned', side: 'end' } } });
            assert.strictEqual(String(target.text.justification), 'TO_BINDING_SIDE');
        }),
    );

    it.effect(
        'refuses a small cap scale on one text, as the document holds it for every text',
        Effect.fnUntraced(function* () {
            const textPreferences = { smallCap: 67 };
            const target = sampleText({ parent: FakeInDesign.domObject('Document', '/document[@id=8]', { createTOC: () => undefined, textPreferences }) });
            assert.strictEqual((yield* Effect.flip(target.change({ character: { smallCapScale: 0.8 } })))._tag, 'SchemaError');
            assert.strictEqual(textPreferences.smallCap, 67);
        }),
    );

    it.effect(
        'writes the settings of several texts inside one undo step of its caller, and names the fields each write set',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const doScript = vi.spyOn(app, 'doScript');
            const texts = [sampleText({ spaceBefore: 1 }), sampleText({ spaceBefore: 2 })];
            const fieldPaths = yield* InDesign.commit(
                'Space paragraphs',
                Effect.forEach(texts, (text) => text.write({ paragraph: { space: { before: 9 } } })),
            );
            assert.deepStrictEqual(fieldPaths, [
                ['spaceBefore', 'spaceAfter'],
                ['spaceBefore', 'spaceAfter'],
            ]);
            assert.deepStrictEqual(yield* Effect.forEach(texts, (text) => Effect.map(text.settings(), ({ paragraph }) => paragraph.space.before)), [9, 9]);
            assert.strictEqual(doScript.mock.calls.length, 1);
        }),
    );

    it.effect.each([
        { capitalization: 'ALL_CAPS', position: 'SUPERSCRIPT', style: ['normal', 'uppercase', 'super'], change: { caps: 'small-caps', transform: { case: 'none' } }, written: ['SMALL_CAPS', 'SUPERSCRIPT'] },
        { capitalization: 'SMALL_CAPS', position: 'SUBSCRIPT', style: ['small-caps', 'none', 'sub'], change: { transform: { case: 'lowercase' }, caps: 'normal' }, written: ['LOWER_CASE', 'SUBSCRIPT'] },
        { capitalization: 'CAP_TO_SMALL_CAP', position: 'OT_SUPERSCRIPT', style: ['all-small-caps', 'none', 'normal'], change: { position: 'sub' }, written: ['CAP_TO_SMALL_CAP', 'SUBSCRIPT'] },
        { capitalization: 'LOWER_CASE', position: 'NORMAL', style: ['normal', 'lowercase', 'normal'], change: { features: { subs: 1 } }, written: ['LOWER_CASE', 'OT_SUBSCRIPT'] },
        { capitalization: 'ALL_CAPS', position: 'SUPERSCRIPT', style: ['normal', 'uppercase', 'super'], change: { features: { ss01: 1 } }, written: ['ALL_CAPS', 'SUPERSCRIPT'] },
        { capitalization: 'SMALL_CAPS', position: 'OT_SUBSCRIPT', style: ['small-caps', 'none', 'normal'], change: { features: { smcp: null, subs: null } }, written: ['NORMAL', 'NORMAL'] },
    ] as const)(
        'reads $capitalization and $position as $style, and writes $change as $written',
        Effect.fnUntraced(function* ({ capitalization, position, style, change, written }) {
            const target = sampleText({ capitalization, position });
            const { character } = yield* target.settings();
            assert.deepStrictEqual([character.caps, character.transform.case, character.position], [...style]);
            yield* target.change({ character: change });
            assert(InDesign.is.Text(target.text));
            assert.deepStrictEqual([target.text.capitalization, target.text.position].map(String), [...written]);
            assert.isEmpty(target.text.opentypeFeatures);
        }),
    );

    it.effect(
        'refuses capitals InDesign has no member for, and writes nothing',
        Effect.fnUntraced(function* () {
            const target = sampleText({ capitalization: 'ALL_CAPS' });
            const failed = yield* Effect.flip(target.change({ character: { caps: 'petite-caps' } }));
            assert.include(failed.message, 'petite-caps with uppercase');
            assert(InDesign.is.Text(target.text));
            assert.strictEqual(String(target.text.capitalization), 'ALL_CAPS');
        }),
    );
});
