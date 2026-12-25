import { assert, describe, it } from '@effect/vitest';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Stream } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('page text', () => {
    it.effect(
        'orders columns by content stream or by place on the page',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({
                width: 600,
                height: 300,
                draw: (page) => {
                    page.drawText('RightTop', { x: 360, y: 214 });
                    page.drawText('RightBottom', { x: 360, y: 196 });
                    page.drawText('LeftTop', { x: 40, y: 220 });
                    page.drawText('LeftBottom', { x: 40, y: 202 });
                },
            });
            const [page, recorded] = yield* Effect.all([document.page(0), document.page(0, { recorded: true })]);
            const layouts = yield* Effect.all([TextLayout.of(page, { order: 'Content' }), TextLayout.of(page, { order: 'Geometric' }), TextLayout.of(recorded, { order: 'Geometric' })]);
            assert.deepStrictEqual(
                layouts.map((layout) => layout.text.split(/\s+/v).filter(Boolean)),
                [
                    ['RightTop', 'RightBottom', 'LeftTop', 'LeftBottom'],
                    ['LeftTop', 'LeftBottom', 'RightTop', 'RightBottom'],
                    ['LeftTop', 'LeftBottom', 'RightTop', 'RightBottom'],
                ],
            );
        }),
    );

    it.effect(
        'extracts text inside the clip rectangle alone',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({
                width: 400,
                height: 200,
                draw: (page) => {
                    page.drawText('LeftSide', { x: 20, y: 100 });
                    page.drawText('RightSide', { x: 260, y: 100 });
                },
            });
            const layouts = yield* Effect.forEach([Box.make({ x: 0, y: 0, width: 200, height: 200 }), Box.make({ x: 0, y: 0, width: 200, height: 50 })], (clipRect) => Effect.flatMap(document.page(0), (page) => TextLayout.of(page, { clipRect })));
            assert.deepStrictEqual(
                layouts.map((layout) => [layout.hasText, layout.text.trim()]),
                [
                    [true, 'LeftSide'],
                    [false, ''],
                ],
            );
        }),
    );

    it.effect(
        'reads a character that stands for no text and a font whose name holds markup',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const page = yield* document.page(0);
            yield* page.paint((register, pdf, { Font }, own) => {
                const font = pdf.addSimpleFont(own(new Font('Helvetica')));
                font.put('BaseFont', pdf.newName('R&D "<Sans>"'));
                font.put('ToUnicode', pdf.addStream('begincmap 1 begincodespacerange <00> <FF> endcodespacerange 2 beginbfchar <41> <0041> <42> <FFFF> endbfchar endcmap', {}));
                return `BT /${register('Font', font)} 12 Tf 72 720 Td (AB) Tj ET`;
            });
            const { blocks, text } = yield* TextLayout.of(page);
            const fonts = blocks.filter(TextLayout.Block.guards.Text).flatMap(({ lines }) => lines.flatMap(({ runs }) => runs.map(({ font }) => font.name)));
            assert.deepStrictEqual([text.trim(), fonts], ['A\u{FFFD}', ['R&D "<Sans>"']]);
        }),
    );

    it.effect(
        'splits lines into words without their punctuation',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['Cafe summary, RESUME 2026', 'Invoice #4291 due'] });
            const { blocks, words } = yield* Effect.flatMap(document.page(0), (page) => TextLayout.of(page));
            const lines = blocks.filter(TextLayout.Block.guards.Text).flatMap((block) => block.lines);
            const charactersByWord = (list: typeof words) => list.map(({ text, characters }) => [text, characters.map((character) => character.text).join('')]);
            const expected = [['Cafe', 'summary', 'RESUME', '2026'].map((word) => [word, word]), ['Invoice', '4291', 'due'].map((word) => [word, word])];
            assert.deepStrictEqual([charactersByWord(words), lines.map((line) => charactersByWord(TextLayout.words([line])))], [expected.flat(), expected]);
        }),
    );

    it.effect.each([
        { query: 'resume', matching: {}, matchCount: 0 },
        { query: /CAFE/v, matching: { ignoreCase: true }, matchCount: 1 },
        { query: 'caf\u{E9}', matching: { ignoreCase: true }, matchCount: 0 },
        { query: 'caf\u{E9}', matching: { ignoreCase: true, ignoreDiacritics: true }, matchCount: 1 },
        { query: 'summary   RESUME #4291', matching: {}, matchCount: 1 },
        { query: /#\d{4}/v, matching: {}, matchCount: 2 },
        { query: '#.', matching: {}, matchCount: 0 },
        { query: 'i', matching: { ignoreCase: true }, matchCount: 1 },
        { query: '', matching: { ignoreCase: true }, matchCount: 0 },
    ])(
        'finds $query $matchCount times under $matching',
        Effect.fnUntraced(function* ({ query, matching, matchCount }) {
            const document = yield* samplePdf({ lines: ['Cafe summary RESUME'], draw: (page) => page.drawText('#4291 and #8820', { x: 72, y: 792 - 72 - 14 }) });
            yield* Annotation.stamp(document, [0], { content: Annotation.StampContent.cases.Text.make({ text: '\u{130}', font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 400, width: 100, height: 60 }) });
            const layout = yield* Effect.flatMap(document.page(0), (page) => TextLayout.of(page));
            assert.strictEqual(layout.search(query, matching).length, matchCount);
        }),
    );

    it.effect(
        'finds digits and letters another keyboard writes, and reads the page as it is written for a pattern',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const words = Array.map(['علي', '۱۲۳', 'Straße', 'café'], (text, index) => Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(Box.make({ x: 72, y: 72 + 40 * index, width: 100, height: 20 })) }));
            const blocks = [Recognition.Block.cases.Paragraph.make({ lines: words.map((word) => Recognition.Line.make({ confidence: 1, words: [word] })) })];
            const layout = yield* Effect.flatMap(document.page(0), (page) => Effect.andThen(Recognition.make({ width: 612, height: 792, x: 0, y: 0, resolution: { x: 72, y: 72 }, rotation: 0, blocks }).write(page), TextLayout.of(page)));
            const everything = { ignoreCase: true, ignoreDiacritics: true };
            assert.deepStrictEqual(
                [layout.search('علی'), layout.search('123'), layout.search('١٢٣'), layout.search('STRASSE', everything), layout.search('cafe', everything), layout.search('strasse'), layout.search('cafe'), layout.search(/۱۲۳/v), layout.search(/123/v), layout.search(/É/v, { ignoreCase: true })].map(
                    (quads) => quads.length,
                ),
                [1, 1, 1, 1, 1, 0, 0, 1, 0, 1],
            );
        }),
    );

    it.effect(
        'searches every page or the chosen ones',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['Invoice one'] }, { lines: ['Letter'] }, { lines: ['Invoice two'] });
            const matches = yield* Effect.forEach([{}, { pages: [2, 1, 0] }], (options) => Stream.runCollect(TextLayout.search(document, 'Invoice', options)));
            assert.deepStrictEqual(
                matches.map((pageMatches) => pageMatches.map(({ page }) => page)),
                [
                    [0, 2],
                    [2, 0],
                ],
            );
        }),
    );

    it.effect(
        'writes the chosen pages as text or markup',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] });
            const [text, html] = yield* Effect.all([TextLayout.write(document, 'text', { pages: [1] }), TextLayout.write(document, 'html')]);
            assert.strictEqual(text.trim(), 'Second');
            assert.deepStrictEqual(
                ['<html>', '>First<', '>Second<'].map((part) => html.includes(part)),
                [true, true, true],
            );
        }),
    );
});
