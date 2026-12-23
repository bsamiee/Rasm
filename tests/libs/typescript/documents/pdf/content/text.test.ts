import { assert, describe, it } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Stream } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('page text', () => {
    it.effect(
        'orders columns by content stream or by place on the page',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(
                yield* samplePdf({
                    width: 600,
                    height: 300,
                    draw: (page) => {
                        page.drawText('RightTop', { x: 360, y: 214 });
                        page.drawText('RightBottom', { x: 360, y: 196 });
                        page.drawText('LeftTop', { x: 40, y: 220 });
                        page.drawText('LeftBottom', { x: 40, y: 202 });
                    },
                }),
            );
            const list = yield* Raster.list(document, 0);
            const layouts = yield* Effect.all([Text.extract({ document, index: 0 }, { order: 'Content' }), Text.extract({ document, index: 0 }, { order: 'Geometric' }), Text.extract(list, { order: 'Geometric' })]);
            assert.deepStrictEqual(
                layouts.map((layout) => layout.text().split(/\s+/v).filter(Boolean)),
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
            const document = yield* Document.open(
                yield* samplePdf({
                    width: 400,
                    height: 200,
                    draw: (page) => {
                        page.drawText('LeftSide', { x: 20, y: 100 });
                        page.drawText('RightSide', { x: 260, y: 100 });
                    },
                }),
            );
            const layouts = yield* Effect.forEach([Box.make({ x: 0, y: 0, width: 200, height: 200 }), Box.make({ x: 0, y: 0, width: 200, height: 50 })], (clipRect) => Text.extract({ document, index: 0 }, { clipRect }));
            assert.deepStrictEqual(
                layouts.map((layout) => [layout.hasText(), layout.text().trim()]),
                [
                    [true, 'LeftSide'],
                    [false, ''],
                ],
            );
        }),
    );

    it.effect(
        'splits lines into words without their punctuation',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Cafe summary, RESUME 2026', 'Invoice #4291 due'] }));
            const words = (yield* Text.extract({ document, index: 0 })).words();
            assert.deepStrictEqual(
                words.map(({ text, characters }) => [text, characters.map((character) => character.text).join('')]),
                ['Cafe', 'summary', 'RESUME', '2026', 'Invoice', '4291', 'due'].map((word) => [word, word]),
            );
        }),
    );

    it.effect.each([
        { query: 'resume', matching: {}, found: 0 },
        { query: 'resume', matching: { ignoreCase: true }, found: 1 },
        { query: 'caf\u{E9}', matching: { ignoreCase: true }, found: 0 },
        { query: 'caf\u{E9}', matching: { ignoreCase: true, ignoreDiacritics: true }, found: 1 },
        { query: 'Cafe   summary', matching: {}, found: 1 },
        { query: /#\d{4}/v, matching: {}, found: 2 },
        { query: '#.', matching: {}, found: 0 },
        { query: 'i', matching: { ignoreCase: true }, found: 1 },
        { query: '', matching: { ignoreCase: true }, found: 0 },
        { query: '  ', matching: {}, found: 0 },
        { query: /z*/v, matching: {}, found: 0 },
    ])(
        'finds $query $found times under $matching',
        Effect.fnUntraced(function* ({ query, matching, found }) {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Cafe summary RESUME', '#4291 and #8820'] }));
            yield* Annotations.stamp(document, [0], { content: Annotations.Content.cases.Text.make({ text: '\u{130}', font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 400, width: 100, height: 60 }) });
            const layout = yield* Text.extract({ document, index: 0 });
            assert.strictEqual(layout.search(query, matching).length, found);
        }),
    );

    it.effect(
        'searches every page or the chosen ones',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Invoice one'] }, { lines: ['Letter'] }, { lines: ['Invoice two'] }));
            const matches = yield* Effect.forEach([{}, { pages: [2, 1, 0] }], (options) => Stream.runCollect(Text.search(document, 'Invoice', options)));
            assert.deepStrictEqual(
                matches.map((held) => held.map(({ page }) => page)),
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
            const document = yield* Document.open(yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] }));
            const [text, html] = yield* Effect.all([Text.write(document, 'text', { pages: [1] }), Text.write(document, 'html')]);
            assert.strictEqual(text.trim(), 'Second');
            assert.deepStrictEqual(
                ['<html>', '>First<', '>Second<'].map((part) => html.includes(part)),
                [true, true, true],
            );
        }),
    );
});
