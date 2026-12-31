import { assert, describe, it } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { PdfDocument } from '@rasm/pdf/document';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Option, Schema, Stream } from 'effect';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const layout = (document: PdfDocument) => Effect.flatMap(document.page(0), (page) => TextLayout.of(page));

// --- [FIXTURES] ------------------------------------------------------------------------

const line = (...words: Array.NonEmptyReadonlyArray<string>) => Recognition.Line.make({ confidence: 1, words: Array.map(words, (text) => Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(Box.make({ x: 0, y: 0, width: 20, height: 10 })) })) });
const recognitionOf = (resolution: number, blocks: Recognition['blocks'], { x = 0, y = 0 }: { readonly x?: number; readonly y?: number } = {}) => Recognition.make({ width: 1224, height: 1584, x, y, resolution: { x: resolution, y: resolution }, rotation: 0, blocks });

const recognizedWords = (resolution: number, ...words: Array.NonEmptyReadonlyArray<{ readonly text: string; readonly box: Box }>) =>
    recognitionOf(resolution, [Recognition.Block.cases.Paragraph.make({ lines: [Recognition.Line.make({ confidence: 1, words: Array.map(words, ({ text, box }) => Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(box) })) })] })]);

// --- [TESTS] ---------------------------------------------------------------------------

describe('recognized text', () => {
    it.for([
        { text: 'A\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}B', slots: ['A', '\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}', 'B'] },
        { text: 'אב 12', slots: ['1', '2', ' ', 'ב', 'א'] },
    ])('places the graphemes of $text from left to right', ({ text, slots }) => {
        const graphemes = Recognition.graphemes(text);
        assert.strictEqual(graphemes.map((grapheme) => grapheme.text).join(''), text);
        assert.deepStrictEqual(
            graphemes.toSorted((left, right) => left.slot - right.slot).map((grapheme) => grapheme.text),
            slots,
        );
    });

    it.prop('gives every grapheme of any text a slot of its own', { text: Schema.String.check(Schema.isMaxLength(48)) }, ({ text }) => {
        const graphemes = Recognition.graphemes(text);
        assert.strictEqual(graphemes.map((grapheme) => grapheme.text).join(''), text);
        assert.sameMembers(
            graphemes.map(({ slot }) => slot),
            [...graphemes.keys()],
        );
    });

    it('reads blocks, list items, and table cells in order', () => {
        const cell = { column: 0, rowSpan: 1, columnSpan: 1, header: false, bounds: Box.make({ x: 0, y: 0, width: 100, height: 20 }) };
        const recognition = recognitionOf(72, [
            Recognition.Block.cases.Paragraph.make({ lines: [line('Intro', 'text'), line('goes', 'on')] }),
            Recognition.Block.cases.List.make({ items: [[line('First')], [line('Second', 'item')]] }),
            Recognition.Block.cases.Table.make({ cells: [Recognition.Cell.make({ ...cell, row: 0, lines: [line('Head')] }), Recognition.Cell.make({ ...cell, row: 1, lines: [line('Cell', '42')] })] }),
            Recognition.Block.cases.Formula.make({ latex: Option.some('x^2'), lines: [line('x2')] }),
        ]);
        assert.strictEqual(recognition.text, 'Intro text\ngoes on\n\nFirst\n\nSecond item\n\nHead\n\nCell 42\n\nx2\n\n');
    });
});

describe('searchable text layer', () => {
    it.effect(
        'places words over the boxes they were recognized in and paints nothing',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const read = recognizedWords(144, { text: 'Scanned', box: Box.make({ x: 60, y: 260, width: 200, height: 40 }) }, { text: 'page', box: Box.make({ x: 300, y: 260, width: 120, height: 40 }) });
            const recognition = recognitionOf(144, read.blocks, { x: 20, y: 40 });
            const words = yield* Effect.flatMap(document.page(0), (page) => recognition.write(page));
            const saved = yield* Effect.flatMap(document.save(), (bytes) => PdfDocument.open(bytes));
            yield* readWithQpdf(document);
            const savedLayout = yield* layout(saved);
            const { data } = yield* Effect.flatMap(saved.page(0), (page) => Raster.render(page, { resolution: 72 }));
            assert.deepStrictEqual([words, savedLayout.text], [2, 'Scanned page\n\n']);
            assert.deepStrictEqual(savedLayout.search('Scanned'), [[Quad.fromBox(Box.make({ x: 40, y: 150, width: 100, height: 20 }))]]);
            assert.isTrue(data.every((sample) => sample === 255));
        }),
    );

    it.effect(
        'spreads glyphs over fonts of at most 256 codes, extending the last one on later pages',
        Effect.fnUntraced(function* () {
            const glyphs = `\u{1F600}${Array.makeBy(259, (offset) => String.fromCodePoint(0x01_00 + offset)).join('')}`;
            const document = yield* samplePdf({}, {});
            const write = (index: number, recognition: Recognition) => Effect.flatMap(document.page(index), (page) => recognition.write(page));
            yield* write(0, recognizedWords(72, { text: glyphs, box: Box.make({ x: 20, y: 40, width: 560, height: 14 }) }));
            yield* write(1, recognizedWords(72, { text: '\u{100}\u{1F601}', box: Box.make({ x: 20, y: 80, width: 120, height: 14 }) }));
            const read = yield* readWithQpdf(document);
            const fonts = [0, 1].map((page) => [0, 1, 2].map((font) => read('pages', page, 'object', '/Resources', '/Font', `/Font${font}`, '/LastChar')));
            assert.deepStrictEqual(fonts, [
                [255, 4, undefined],
                [255, 4, undefined],
            ]);
            assert.deepStrictEqual(yield* pageTexts(document), [glyphs, '\u{100}\u{1F601}']);
        }),
    );

    it.effect(
        'leaves out words over text the page already holds',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['Native'] });
            const recognition = recognizedWords(72, { text: 'Again', box: Box.make({ x: 72, y: 60, width: 60, height: 20 }) }, { text: 'Added', box: Box.make({ x: 72, y: 200, width: 60, height: 20 }) });
            const words = yield* Effect.flatMap(document.page(0), (page) => recognition.write(page));
            const { text } = yield* layout(document);
            assert.deepStrictEqual([words, text.split(/\s+/v).filter(Boolean)], [1, ['Native', 'Added']]);
        }),
    );

    it.effect.each([
        { name: 'pages without text', selected: {}, expected: [{ page: 1, wordCount: 1 }] },
        { name: 'the pages asked for', selected: { pages: [0] }, expected: [{ page: 0, wordCount: 1 }] },
    ])(
        'recognizes $name',
        Effect.fnUntraced(function* ({ selected, expected }) {
            const document = yield* samplePdf({ lines: ['Native'] }, {});
            const recognition = recognizedWords(72, { text: 'Scanned', box: Box.make({ x: 72, y: 200, width: 60, height: 20 }) });
            const progress = yield* Recognition.makeSearchable(document, { resolution: 72, languages: [new Intl.Locale('en')], ...selected }).pipe(Stream.runCollect, Effect.provideService(Recognizer, { recognize: () => Effect.succeed(recognition) }));
            assert.deepStrictEqual(progress, expected);
        }),
    );
});
