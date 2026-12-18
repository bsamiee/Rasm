import { assert, describe, it } from '@effect/vitest';
import { Raster } from '@rasm/pdf/content/raster';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { TextLayer } from '@rasm/pdf/ocr/text-layer';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Stream } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const recognized = (...words: Array.NonEmptyReadonlyArray<{ readonly text: string; readonly box: Box }>) =>
    Recognition.make({ width: 612, height: 792, rotation: 0, blocks: [Recognition.Block.cases.Paragraph.make({ lines: [Recognition.Line.make({ confidence: 1, words: Array.map(words, ({ text, box }) => Recognition.Word.make({ text, confidence: 1, quad: Quad.fromBox(box) })) })] })] });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('searchable text layer', () => {
    it.effect(
        'places searchable words over their recognized boxes and paints nothing',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const written = yield* TextLayer.write(document, 0, { recognition: recognized({ text: 'Scanned', box: Box.make({ x: 80, y: 300, width: 200, height: 40 }) }, { text: 'page', box: Box.make({ x: 320, y: 300, width: 120, height: 40 }) }), resolution: 144 });
            const bytes = yield* Document.save(document);
            yield* qpdf(bytes);
            const saved = { document: yield* Document.open(bytes), index: 0 };
            const layout = yield* Text.extract(saved);
            const pixmap = yield* Raster.render(saved, { resolution: 72, colorSpace: 'RGB' });
            assert.deepStrictEqual([written, layout.text()], [{ words: 2 }, 'Scanned page\n\n']);
            assert.deepStrictEqual(layout.search('Scanned'), [[Quad.fromBox(Box.make({ x: 40, y: 150, width: 100, height: 20 }))]]);
            assert.isTrue(pixmap.getPixels().every((sample) => sample === 255));
        }),
    );

    it.effect(
        'spreads glyphs over fonts of at most 256 codes',
        Effect.fnUntraced(function* () {
            const glyphs = Array.makeBy(260, (offset) => String.fromCodePoint(0x01_00 + offset)).join('');
            const document = yield* Document.open(yield* samplePdf({}));
            yield* TextLayer.write(document, 0, { recognition: recognized({ text: glyphs, box: Box.make({ x: 20, y: 40, width: 560, height: 14 }) }, { text: '\u{1F600}\u{1F680}', box: Box.make({ x: 20, y: 80, width: 120, height: 14 }) }), resolution: 72 });
            const read = yield* qpdf(yield* Document.save(document));
            const fonts = ['pages', 0, 'object', '/Resources', '/Font'] as const;
            const text = (yield* Text.extract({ document, index: 0 })).text();
            assert.deepStrictEqual([read(...fonts, '/GlyphLess0', '/LastChar'), read(...fonts, '/GlyphLess1', '/LastChar'), read(...fonts, '/GlyphLess2')], [255, 6, undefined]);
            assert.include(text, glyphs);
            assert.include(text, '\u{1F600}\u{1F680}');
        }),
    );

    it.effect(
        'extends one font across pages',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}, {}));
            const box = Box.make({ x: 72, y: 200, width: 60, height: 20 });
            yield* TextLayer.write(document, 0, { recognition: recognized({ text: 'abc', box }), resolution: 72 });
            yield* TextLayer.write(document, 1, { recognition: recognized({ text: 'cde', box }), resolution: 72 });
            const read = yield* qpdf(yield* Document.save(document));
            const [first, second] = [0, 1].map((page) => document.findPage(page).get('Resources', 'Font', 'GlyphLess0').asIndirect());
            assert.deepStrictEqual([first, read('pages', 1, 'object', '/Resources', '/Font', '/GlyphLess0', '/LastChar')], [second, 4]);
        }),
    );

    it.effect(
        'leaves out words over text the page already holds',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Native'] }));
            const written = yield* TextLayer.write(document, 0, { recognition: recognized({ text: 'Again', box: Box.make({ x: 72, y: 60, width: 60, height: 20 }) }, { text: 'Added', box: Box.make({ x: 72, y: 200, width: 60, height: 20 }) }), resolution: 72 });
            assert.deepStrictEqual([written, (yield* Text.extract({ document, index: 0 })).search('Again')], [{ words: 1 }, []]);
        }),
    );

    it.effect.each([
        { name: 'pages without text', selected: {}, expected: [{ page: 1, words: 1 }] },
        { name: 'the pages asked for', selected: { pages: [0] }, expected: [{ page: 0, words: 1 }] },
    ])(
        'recognizes $name',
        Effect.fnUntraced(function* ({ selected, expected }) {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Native'] }, {}));
            const progress = yield* TextLayer.recognize(document, { resolution: 72, languages: [new Intl.Locale('en')], ...selected }).pipe(
                Stream.runCollect,
                Effect.provideService(Recognizer, { recognize: () => Effect.succeed(recognized({ text: 'Scanned', box: Box.make({ x: 72, y: 200, width: 60, height: 20 }) })) }),
            );
            assert.deepStrictEqual(progress, expected);
        }),
    );

    it.effect.each([
        { name: 'a resolution of zero', page: 0, resolution: 0, expected: 'SchemaError' },
        { name: 'a page the document lacks', page: 9, resolution: 72, expected: 'NoSuchElementError' },
    ])(
        'refuses $name',
        Effect.fnUntraced(function* ({ page, resolution, expected }) {
            const document = yield* Document.open(yield* samplePdf({}));
            const { _tag } = yield* TextLayer.write(document, page, { recognition: recognized({ text: 'x', box: Box.make({ x: 10, y: 10, width: 10, height: 10 }) }), resolution }).pipe(Effect.flip);
            assert.strictEqual(_tag, expected);
        }),
    );
});
