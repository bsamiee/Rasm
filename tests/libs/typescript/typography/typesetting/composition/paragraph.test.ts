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
        'keeps a nowrap paragraph on one line however narrow the measure',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const nowrap = yield* makeParagraph('alpha beta gamma delta', inter, { paragraph: ParagraphStyle.make({ whiteSpace: { collapse: 'collapse', wrap: 'nowrap' } }) });

            assert.strictEqual(nowrap.compose(60).length, 1);
        }),
    );

    methods.effect(
        'aligns the decimal point of a tabbed figure on its character stop and ends the line at the end stop',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const text = 'Item\t12.50\tEnd';
            const point = text.indexOf('.');
            const tabbed = yield* makeParagraph(text, inter, {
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
            const [line] = tabbed.compose(260);
            const decimal = yield* Effect.fromNullishOr(
                line
                    .placed()
                    .flatMap(({ glyphs }) => glyphs)
                    .find(({ cluster }) => cluster === point),
            );

            assert.closeTo(line.advance(), 220, 1e-6);
            assert.closeTo(decimal.pen.x + decimal.xOffset, 120, 1e-6);
        }),
    );

    methods.effect(
        'indents the lines an initial letter sinks into and no line after them',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const dropCap = yield* makeParagraph(PROSE, inter, { paragraph: ParagraphStyle.make({ initialLetter: Option.some({ size: 3, sink: Option.some(3) }) }) });
            const [, second, third, fourth] = dropCap.compose(200);

            assert.isAbove(yield* Effect.fromNullishOr(second?.offset), 0);
            assert.strictEqual(third?.offset, second?.offset);
            assert.strictEqual(fourth?.offset, 0);
        }),
    );

    methods.effect.each([
        { margins: { _tag: 'Optical', hanging: 'all-line-edges' }, hangs: true },
        { margins: { _tag: 'Flush' }, hangs: false },
    ] as const)(
        'hangs an opening quote past the start edge only under $margins._tag margins',
        Effect.fnUntraced(function* ({ margins, hangs }) {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const quoted = yield* makeParagraph('"Typography," said the printer.', inter, { paragraph: ParagraphStyle.make({ margins }) });
            const [line] = quoted.compose(400);

            assert.strictEqual(line.hang.start > 0, hangs);
        }),
    );

    methods.effect.each([
        { word: 20, hyphenates: true },
        { word: 21, hyphenates: false },
    ])(
        'hyphenates the 20-letter word internationalization only when the word limit is at most its length, here $word',
        Effect.fnUntraced(function* ({ word, hyphenates }) {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const limited = yield* makeParagraph('internationalization', inter, { paragraph: ParagraphStyle.make({ hyphens: 'auto', hyphenateLimitChars: { word: Option.some(word), before: Option.none(), after: Option.none() } }) });

            assert.strictEqual(
                limited.breaks.breaks.some((point) => point._tag === 'Hyphenation'),
                hyphenates,
            );
        }),
    );

    methods.effect(
        'fills a justified line of prose to its measure',
        Effect.fnUntraced(function* () {
            const flex = yield* Face.open(Face.Source.make({ data: GOOGLE_SANS_WOFF2 }));
            const justified = yield* makeParagraph(PROSE, flex, { paragraph: ParagraphStyle.make({ alignment: { _tag: 'Justified', last: 'start', single: 'justified' }, spacing: { word: { min: 0.75, desired: 1, max: 1.5 }, letter: { min: -0.02, desired: 0, max: 0.05 }, glyph: { min: 0.9, desired: 1, max: 1.1 } } }) });
            const [first] = justified.compose(200);

            assert.closeTo(first.advance(), 200, 4);
        }),
    );

    methods.effect.each(['Tatweel', 'Stretched'] as const)(
        'elongates Arabic letters with %s kashida to fill a justified line',
        Effect.fnUntraced(function* (kashida) {
            const arabic = yield* Face.open(
                Face.Source.make({
                    data: syntheticFont({
                        family: 'ArabicProbe',
                        glyphs: [
                            { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                            { name: 'alef', unicode: 0x06_27, advance: 400, right: 300, top: 700 },
                            { name: 'beh', unicode: 0x06_28, advance: 600, right: 500, top: 500 },
                            { name: 'seen', unicode: 0x06_33, advance: 700, right: 600, top: 500 },
                            { name: 'tatweel', unicode: 0x06_40, advance: 200, right: 200, top: 150 },
                            { name: 'lam', unicode: 0x06_44, advance: 500, right: 400, top: 700 },
                            { name: 'meem', unicode: 0x06_45, advance: 600, right: 500, top: 500 },
                        ],
                    }),
                }),
            );
            const paragraph = yield* makeParagraph('سلام بسلام', arabic, {
                paragraph: ParagraphStyle.make({ direction: Option.some('RTL'), alignment: { _tag: 'Justified', last: 'justified', single: 'justified' }, kashida: ParagraphStyle.fields.kashida.schema.cases[kashida].make({ lower: 1, upper: 6 }) }),
                character: CharacterStyle.make({ size: 20, language: Option.some('ar') }),
            });
            const measure = paragraph.measure(Infinity).width + 32;
            const [line] = paragraph.compose(measure);

            assert.isAbove(line.addedWidths.kashida, 0);
            assert.closeTo(line.advance(), measure, 1e-6);
        }),
    );

    methods.effect(
        'spaces French punctuation by an eighth of an em before each of its two marks and English not at all',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const autospace = { spacing: { _tag: 'Spaced', contexts: ['punctuation'], existing: 'insert' }, size: 0.125 } as const;
            const [french = 0, english = 0] = yield* Effect.forEach(['fr', 'en'], (language) => Effect.map(makeParagraph('bonjour; monde!', inter, { character: CharacterStyle.make({ size: 20, language: Option.some(language), autospace }) }), (paragraph) => paragraph.compose(400)[0].advance()));

            assert.closeTo(french - english, 2 * 0.125 * 20, 1e-6);
        }),
    );
});
