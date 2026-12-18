import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const GOOGLE_SANS_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);
const PROSE = 'Typography is the art and technique of arranging type to make written language legible, readable, and appealing when displayed.';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeParagraph = (text: string, face: Face, options: { readonly paragraph?: ParagraphStyle; readonly character?: CharacterStyle } = {}) =>
    Paragraph.of(text, options.paragraph ?? ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: options.character ?? CharacterStyle.make({ size: 16, language: Option.some('en') }), font: FontStack.of([face]) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Paragraph composition', (methods) => {
    methods.effect.each([
        { collapse: 'collapse' as const, source: 'a   b\nc', expected: 'a b c' },
        { collapse: 'collapse' as const, source: '漢\n字', expected: '漢字' },
        { collapse: 'preserve-breaks' as const, source: 'a   b\n  c', expected: 'a b\nc' },
        { collapse: 'discard' as const, source: 'a   b\nc', expected: 'abc' },
        { collapse: 'preserve' as const, source: 'a  \nb', expected: 'a  \nb' },
        { collapse: 'preserve-spaces' as const, source: 'a\nb', expected: 'a b' },
        { collapse: 'break-spaces' as const, source: 'a  b', expected: 'a  b' },
    ] as const)(
        'applies whiteSpace.collapse $collapse on "$source"',
        Effect.fnUntraced(function* ({ collapse, source, expected }) {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const paragraph = yield* makeParagraph(source, inter, { paragraph: ParagraphStyle.make({ whiteSpace: { collapse, wrap: 'wrap' } }) });
            assert.strictEqual(paragraph.text, expected);
        }),
    );

    methods.effect(
        'fits each line greedily or minimizes paragraph-wide badness across competing breakpoints',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(
                Face.Source.make({
                    data: syntheticFont({
                        family: 'BreakProbe',
                        glyphs: [
                            { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
                            { name: 'space', unicode: 0x20, advance: 500, right: 0, top: 0 },
                        ],
                    }),
                }),
            );
            const text = 'AAA AA AA AAAAA';
            const firstFit = yield* makeParagraph(text, face, { paragraph: ParagraphStyle.make({ breaking: { _tag: 'FirstFit' } }) });
            const totalFit = yield* makeParagraph(text, face, { paragraph: ParagraphStyle.make({ breaking: ParagraphStyle.fields.breaking.schema.cases.TotalFit.make({}) }) });
            assert.deepStrictEqual(
                firstFit.compose(48).map((line) => line.runs.map(({ span }) => span.slice(text)).join('')),
                ['AAA AA', 'AA', 'AAAAA'],
            );
            assert.deepStrictEqual(
                totalFit.compose(48).map((line) => line.runs.map(({ span }) => span.slice(text)).join('')),
                ['AAA', 'AA AA', 'AAAAA'],
            );
        }),
    );

    methods.effect(
        'handles nowrap, tabs with decimal alignment and dot leaders, drop caps, optical margins, and hyphenateLimitChars',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));

            const nowrap = yield* makeParagraph('alpha beta gamma delta', inter, { paragraph: ParagraphStyle.make({ whiteSpace: { collapse: 'collapse', wrap: 'nowrap' } }) });
            assert.strictEqual(nowrap.compose(60).length, 1);

            const tabbed = yield* makeParagraph('Item\t12.50\tEnd', inter, {
                paragraph: ParagraphStyle.make({
                    whiteSpace: { collapse: 'preserve', wrap: 'wrap' },
                    tabs: {
                        size: { _tag: 'Spaces', count: 4 },
                        stops: [
                            { position: 120, alignment: { _tag: 'Character', character: '.' }, leader: Option.some('.') },
                            { position: 220, alignment: { _tag: 'End' }, leader: Option.none() },
                        ],
                    },
                }),
            });
            const [tabLine] = tabbed.compose(260);
            assert.closeTo(tabLine.advance(), 220, 1e-6);
            const decimal = tabLine
                .placed()
                .filter(({ run }) => run.span.contains('Item\t12'.length))
                .flatMap(({ glyphs }) => glyphs)
                .find(({ cluster }) => cluster === 'Item\t12'.length);
            assert.isDefined(decimal);
            assert.closeTo(decimal.pen.x + decimal.xOffset, 120, 1e-6);

            const dropCap = yield* makeParagraph(PROSE, inter, { paragraph: ParagraphStyle.make({ initialLetter: Option.some({ size: 3, sink: Option.some(3) }) }) });
            const dropLines = dropCap.compose(200);
            assert.isAbove(dropLines.length, 3);
            const [firstDrop, secondDrop] = dropLines;
            assert.isDefined(secondDrop);
            assert.isAbove(secondDrop.offset, firstDrop.offset);

            const optical = yield* makeParagraph('"Typography," said the printer.', inter, { paragraph: ParagraphStyle.make({ margins: { _tag: 'Optical', hanging: 'all-line-edges' } }) });
            const [opticalLine] = optical.compose(400);
            assert.isAbove(opticalLine.hang.start, 0);

            const limited = yield* makeParagraph('internationalization', inter, { paragraph: ParagraphStyle.make({ hyphens: 'auto', hyphenateLimitChars: { word: Option.some(25), before: Option.none(), after: Option.none() } }) });
            assert.isFalse(limited.breaks.breaks.some((point) => point._tag === 'Hyphenation'));
        }),
    );

    methods.effect(
        'justifies prose with word/letter/glyph/wdth mechanisms, elongates Arabic with Tatweel and Stretched kashida, and applies French punctuation autospace',
        Effect.fnUntraced(function* () {
            const flex = yield* Face.open(Face.Source.make({ data: GOOGLE_SANS_WOFF2 }));
            const justified = yield* makeParagraph(PROSE, flex, { paragraph: ParagraphStyle.make({ alignment: { _tag: 'Justified', last: 'start', single: 'justified' }, spacing: { word: { min: 0.75, desired: 1, max: 1.5 }, letter: { min: -0.02, desired: 0, max: 0.05 }, glyph: { min: 0.9, desired: 1, max: 1.1 } } }) });
            const [firstJustified] = justified.compose(200);
            assert.closeTo(firstJustified.advance(), 200, 4);

            const arabicData = syntheticFont({
                family: 'ArabicProbe',
                glyphs: [
                    { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                    { name: 'alef', unicode: 0x06_27, advance: 400, right: 300, top: 700 },
                    { name: 'beh', unicode: 0x06_28, advance: 600, right: 500, top: 500 },
                    { name: 'teh', unicode: 0x06_2a, advance: 600, right: 500, top: 500 },
                    { name: 'seen', unicode: 0x06_33, advance: 700, right: 600, top: 500 },
                    { name: 'tatweel', unicode: 0x06_40, advance: 200, right: 200, top: 150 },
                    { name: 'lam', unicode: 0x06_44, advance: 500, right: 400, top: 700 },
                    { name: 'meem', unicode: 0x06_45, advance: 600, right: 500, top: 500 },
                ],
            });
            const arabicFace = yield* Face.open(Face.Source.make({ data: arabicData }));
            const arabicText = 'سلام بسلام';
            const { Tatweel, Stretched } = ParagraphStyle.fields.kashida.schema.cases;
            const character = CharacterStyle.make({ size: 20, language: Option.some('ar') });
            const paragraphs = yield* Effect.forEach([Tatweel, Stretched], ({ make }) =>
                makeParagraph(arabicText, arabicFace, { paragraph: ParagraphStyle.make({ direction: Option.some('RTL'), alignment: { _tag: 'Justified', last: 'justified', single: 'justified' }, kashida: make({ lower: 1, upper: 6 }) }), character }),
            );
            const [natural] = paragraphs;
            assert.isDefined(natural);
            const measure = natural.measure(Infinity).width + 32;
            paragraphs.forEach((paragraph) => {
                const [line] = paragraph.compose(measure);
                assert.isAbove(line.addedWidths.kashida, 0);
            });

            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const frenchAutospace = { spacing: { _tag: 'Spaced', contexts: ['punctuation'], existing: 'insert' }, size: 0.125 } as const;
            const frPara = yield* makeParagraph('bonjour; monde!', inter, { character: CharacterStyle.make({ size: 20, language: Option.some('fr'), autospace: frenchAutospace }) });
            const enPara = yield* makeParagraph('bonjour; monde!', inter, { character: CharacterStyle.make({ size: 20, language: Option.some('en'), autospace: frenchAutospace }) });
            assert.isAbove(frPara.compose(400)[0].advance(), enPara.compose(400)[0].advance());
        }),
    );
});
