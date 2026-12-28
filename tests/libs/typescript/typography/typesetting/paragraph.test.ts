import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { Line } from '@rasm/typesetting/composition/line';
import type { FontFace } from '@rasm/typesetting/font/face';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import { Array, Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const INTER_BYTES = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const INTER = FontLoader.use(({ open }) => open(INTER_BYTES));
const PROSE = 'Typography is the art and technique of arranging type to make written language legible, readable, and appealing when displayed.';

const makeParagraph = (text: string, face: FontFace, options: Omit<Parameters<typeof Paragraph.of>[1], 'families'> = {}) => Paragraph.of(text, { families: [[face]], character: { size: 16, language: 'en' }, ...options });

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('Paragraph', (methods) => {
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
            const inter = yield* INTER;
            const paragraph = yield* makeParagraph(source, inter, { paragraph: { whiteSpace: { collapse, wrap: 'wrap' } } });
            assert.strictEqual(paragraph.text, expected);
        }),
    );

    methods.effect(
        'fits each line greedily or minimizes paragraph-wide badness across competing breakpoints',
        Effect.fnUntraced(function* () {
            const face = yield* FontLoader.use((loader) =>
                loader.open(
                    sampleFont({
                        family: 'BreakProbe',
                        glyphs: [
                            { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
                            { name: 'space', unicode: 0x20, advance: 500, right: 0, top: 0 },
                        ],
                    }),
                ),
            );
            const text = 'AAA AA AA AAAAA';
            const breaks = ParagraphStyle.Breaking.cases;
            const layouts = yield* Effect.forEach([breaks.FirstFit.make({}), breaks.TotalFit.make({})], (breaking) => makeParagraph(text, face, { paragraph: { breaking } }).pipe(Effect.map((paragraph) => paragraph.compose(48).map((line) => line.runs.map(({ span }) => span.slice(text)).join('')))));
            assert.deepStrictEqual(layouts, [
                ['AAA AA', 'AA', 'AAAAA'],
                ['AAA', 'AA AA', 'AAAAA'],
            ]);
        }),
    );

    methods.effect(
        'keeps a nowrap paragraph together at a measure that wraps its words onto separate lines',
        Effect.fnUntraced(function* () {
            const text = 'alpha beta gamma delta';
            const inter = yield* INTER;
            const paragraphs = yield* Effect.forEach(['nowrap', 'wrap'] as const, (wrap) => makeParagraph(text, inter, { paragraph: { whiteSpace: { collapse: 'collapse', wrap }, breaking: { _tag: 'FirstFit' } } }));
            assert.deepStrictEqual(
                paragraphs.map((paragraph) => paragraph.compose(60).map(({ runs }) => runs.map(({ span }) => span.slice(text)).join(''))),
                [[text], ['alpha', 'beta', 'gamma', 'delta']],
            );
        }),
    );

    methods.effect(
        'aligns the decimal point of a tabbed figure on its character stop and ends the line at the end stop',
        Effect.fnUntraced(function* () {
            const inter = yield* INTER;
            const text = 'Item\t12.50\tEnd';
            const point = text.indexOf('.');
            const character = text.charAt(point);
            const stops = [
                { position: 120, alignment: { _tag: 'Character', character }, leader: character },
                { position: 220, alignment: { _tag: 'End' } },
            ] as const;
            const tabbed = yield* makeParagraph(text, inter, { paragraph: { whiteSpace: { collapse: 'preserve', wrap: 'wrap' }, tabs: { size: { _tag: 'Spaces', count: 4 }, stops } } });
            const [line] = tabbed.compose(260);
            const decimal = yield* Effect.fromNullishOr(
                line
                    .placedRuns()
                    .flatMap(({ glyphs }) => glyphs)
                    .find(({ cluster }) => cluster === point),
            );

            assert.closeTo(line.advance(), stops[1].position, 1e-6);
            assert.closeTo(decimal.pen.x + decimal.xOffset, stops[0].position, 1e-6);
        }),
    );

    methods.effect(
        'indents the lines an initial letter sinks into and no line after them',
        Effect.fnUntraced(function* () {
            const inter = yield* INTER;
            const dropCap = yield* makeParagraph(PROSE, inter, { paragraph: { initialLetter: { size: 3, sink: 3 } } });
            const [, second, third, fourth] = dropCap.compose(200);

            assert.isAbove(yield* Effect.fromNullishOr(second?.offset), 0);
            assert.strictEqual(third?.offset, second?.offset);
            assert.strictEqual(fourth?.offset, 0);
        }),
    );

    methods.effect.each([
        { marginAlignment: { _tag: 'Optical', hangingPunctuation: 'all-line-edges' }, hangs: true },
        { marginAlignment: { _tag: 'Flush' }, hangs: false },
    ] as const)(
        'hangs an opening quote past the start edge only under $marginAlignment._tag margin alignment',
        Effect.fnUntraced(function* ({ marginAlignment, hangs }) {
            const inter = yield* INTER;
            const quoted = yield* makeParagraph('"Typography," said the printer.', inter, { paragraph: { marginAlignment } });
            const [line] = quoted.compose(400);

            assert.strictEqual(line.hang.start > 0, hangs);
        }),
    );

    methods.effect.each([
        { extra: 0, hyphenates: true },
        { extra: 1, hyphenates: false },
    ])(
        'tests hyphenation with the minimum word length set to the word length plus $extra',
        Effect.fnUntraced(function* ({ extra, hyphenates }) {
            const inter = yield* INTER;
            const text = 'internationalization';
            const limited = yield* makeParagraph(text, inter, { paragraph: { hyphens: 'auto', hyphenateLimitChars: { word: text.length + extra } } });

            assert.strictEqual(
                limited.segmentation.breaks.some((point) => point._tag === 'Hyphenation'),
                hyphenates,
            );
        }),
    );

    methods.effect(
        'fills a justified line of prose to its measure',
        Effect.fnUntraced(function* () {
            const flex = yield* FontLoader.use((loader) => loader.open(readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2')))));
            const justified = yield* makeParagraph(PROSE, flex, { paragraph: { alignment: { _tag: 'Justified', last: 'start', single: 'justified' }, spacing: { word: { min: 0.75, desired: 1, max: 1.5 }, letter: { min: -0.02, desired: 0, max: 0.05 }, glyph: { min: 0.9, desired: 1, max: 1.1 } } } });
            const [first] = justified.compose(200);

            assert.closeTo(first.advance(), 200, 1e-6);
        }),
    );

    methods.effect.each(['Tatweel', 'Stretched'] as const)(
        'elongates Arabic letters with %s kashida to fill a justified line',
        Effect.fnUntraced(function* (kashida) {
            const arabic = yield* FontLoader.use((loader) =>
                loader.open(
                    sampleFont({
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
                ),
            );
            const paragraph = yield* makeParagraph('سلام بسلام', arabic, { paragraph: { direction: 'RTL', alignment: { _tag: 'Justified', last: 'justified', single: 'justified' }, kashida: { _tag: kashida, lower: 1, upper: 6 } }, character: { size: 20, language: 'ar' } });
            const measure = paragraph.measure(Infinity).width + 32;
            const [line] = paragraph.compose(measure);

            assert.isAbove(line.addedWidths.kashida, 0);
            assert.closeTo(line.advance(), measure, 1e-6);
        }),
    );

    methods.effect(
        'spaces French punctuation by an eighth of an em before each of its two marks and English not at all',
        Effect.fnUntraced(function* () {
            const inter = yield* INTER;
            const typography = { size: 20, autospace: { spacing: { _tag: 'Spaced', contexts: ['punctuation'], existing: 'insert' }, size: 0.125 } } as const;
            const advance = (language: string) => Effect.map(makeParagraph('bonjour; monde!', inter, { character: { ...typography, language } }), (paragraph) => paragraph.compose(400)[0].advance());
            const [french, english] = yield* Effect.all([advance('fr'), advance('en')]);

            assert.closeTo(french - english, 2 * typography.autospace.size * typography.size, 1e-6);
        }),
    );

    methods.effect.each([
        { style: 'first fit', paragraph: { breaking: { _tag: 'FirstFit' } } },
        { style: 'total fit', paragraph: { breaking: { _tag: 'TotalFit' } } },
        { style: 'total fit beside a tab', paragraph: { breaking: { _tag: 'TotalFit' }, whiteSpace: { collapse: 'preserve' } }, text: `Term\t${PROSE}` },
    ] as const)(
        'measures at every width the lines and height it then composes under $style',
        Effect.fnUntraced(function* ({ paragraph: style, ...fixture }) {
            const paragraph = yield* makeParagraph('text' in fixture ? fixture.text : PROSE, yield* INTER, { paragraph: style });
            assert.deepStrictEqual(
                Array.makeBy(12, (step) => paragraph.measure(140 + step * 37)).map(({ lines }) => lines),
                Array.makeBy(12, (step) => paragraph.compose(140 + step * 37).length),
            );
        }),
    );

    methods.effect.prop(
        'keeps an unmeasured label on one line whatever its indents',
        { start: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1000 })), end: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1000 })) },
        Effect.fnUntraced(function* ({ start, end }) {
            const paragraph = yield* makeParagraph('A label of six short words', yield* INTER, { paragraph: { indent: { start, end } } });
            assert.lengthOf(paragraph.compose(), 1);
        }),
    );

    methods.effect.each([
        { cut: 'prose', text: PROSE, options: {}, ending: '…' },
        { cut: 'prose under a stated ending', text: PROSE, options: { ellipsis: ' [more]' }, ending: ' [more]' },
        { cut: 'a line holding a tab', text: `${PROSE.slice(0, 40)}\t${PROSE}`, options: {}, ending: '…' },
    ])(
        'ends the last of 2 allowed lines of $cut with "$ending" at the last character that still fits its measure',
        Effect.fnUntraced(function* ({ text, options, ending }) {
            const paragraph = yield* makeParagraph(text, yield* INTER, { paragraph: { whiteSpace: { collapse: 'preserve' } } });
            const lines = paragraph.compose(300, { limit: { lines: 2, ...options } });
            const last = Array.lastNonEmpty(lines);
            const lineText = last.runs.flatMap(Line.Run.$match({ Shaped: ({ shaped }) => [shaped.span.slice(shaped.text)], Inline: () => [] })).join('');
            assert.deepStrictEqual({ lines: lines.length, ending: lineText.slice(-ending.length) }, { lines: 2, ending });
            assert.isAtMost(last.advance(), 300);
            assert.isAbove(last.advance() + 2 * 16, 300);
        }),
    );

    methods.effect(
        'writes the ellipsis as three periods in a face without the character',
        Effect.fnUntraced(function* () {
            const face = yield* FontLoader.use((loader) =>
                loader.open(
                    sampleFont({
                        glyphs: [
                            { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
                            { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                            { name: 'period', unicode: 0x2e, advance: 250, right: 100, top: 100 },
                        ],
                    }),
                ),
            );
            const paragraph = yield* Paragraph.of('AAA AAA AAA', { families: [[face]], character: { size: 10 } });
            const [line] = paragraph.compose(24, { limit: { lines: 1 } });
            assert.deepStrictEqual(line.runs.flatMap(Line.Run.$match({ Shaped: ({ shaped }) => [shaped.span.slice(shaped.text)], Inline: () => [] })), ['AAA...']);
        }),
    );

    methods.effect(
        'keeps the text a box stands for in the source and never breaks a line inside it, refusing a box of less than no height',
        Effect.fnUntraced(function* () {
            const box = { _tag: 'Inline', text: 'the binomial (ضریب) coefficient', width: 60, ascent: 12, descent: 4 } as const;
            const content = ['Expand by ', box, ' and collect the terms of each power.'] as const;
            const settings = { families: [[yield* INTER]], character: { size: 16, language: 'en' } } as const;
            const paragraph = yield* Paragraph.of(content, settings);
            const boxTexts = Array.makeBy(20, (step) => paragraph.compose(90 + step * 20).flatMap(({ runs }) => runs.filter(Line.Run.$is('Inline')).map(({ span }) => span.slice(paragraph.source))));
            assert.deepStrictEqual(boxTexts, Array.replicate([box.text], 20));
            assert.isTrue(Schema.isSchemaError(yield* Effect.flip(Paragraph.of([{ ...box, ascent: -5 }], settings))));
        }),
    );

    methods.effect(
        'gives the quote after a hung opening quote the optical offset it takes at a line start of its own',
        Effect.fnUntraced(function* () {
            const inter = yield* INTER;
            const hungBy = (text: string, hangingPunctuation: 'none' | 'all-line-edges') =>
                Effect.map(Paragraph.of(text, { families: [[inter]], character: { size: 16, kerning: { _tag: 'None' } }, paragraph: { marginAlignment: { _tag: 'Optical', hangingPunctuation } } }), (paragraph) => paragraph.compose(400)[0].hang.start);
            const alone = yield* hungBy('\u{2018}Twas', 'none');
            assert.isAbove(alone, 0);
            assert.closeTo(yield* hungBy('\u{201C}\u{2018}Twas', 'all-line-edges'), inter.at({ size: 16, kerning: { _tag: 'None' } }).advance(0x20_1c) + alone, 1e-6);
        }),
    );

    methods.effect(
        'refuses vertical lines, which it cannot set, in place of answering horizontal ones',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(makeParagraph('縦書き', yield* INTER, { paragraph: { writingMode: 'vertical-rl' } }));
            assert.strictEqual(error._tag === 'TypesettingError' ? error.reason._tag : error._tag, 'Unsupported');
        }),
    );
});
