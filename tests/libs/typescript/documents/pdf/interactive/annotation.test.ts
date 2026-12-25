import { assert, describe, it } from '@effect/vitest';
import { rgb } from '@libpdf/core';
import { OptionalContent } from '@rasm/pdf/content/optional-content';
import { Raster } from '@rasm/pdf/content/raster';
import { PdfDocument } from '@rasm/pdf/document';
import { Annotation } from '@rasm/pdf/interactive/annotation';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Effect } from 'effect';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('page annotations', () => {
    it.effect(
        'reads back every property written to an annotation',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const annotations = [
                Annotation.cases.Square.make({ rect: Box.make({ x: 50, y: 50, width: 120, height: 60 }), contents: 'Box', author: 'Reviewer', color: [1, 0, 0], interiorColor: [0, 1, 0], border: { width: 2, style: 'Dashed', dashes: [4, 2] } }),
                Annotation.cases.Line.make({ line: [Point.of(40, 200), Point.of(220, 200)], endings: { start: 'None', end: 'ClosedArrow' }, intent: 'LineArrow', contents: 'Arrow' }),
                Annotation.cases.FreeText.make({ rect: Box.make({ x: 50, y: 260, width: 180, height: 36 }), contents: 'Note', defaultAppearance: { font: 'Helv', size: 12, color: [0, 0, 1] }, justification: 'Center' }),
            ];
            const page = yield* document.page(0);
            yield* Effect.forEach(annotations, (annotation) => Annotation.add(page, annotation));
            const saved = yield* document.save();
            const listed = yield* Effect.flatMap(PdfDocument.open(saved), (opened) => opened.page(0)).pipe(Effect.flatMap(Annotation.list));
            assert.containSubset(listed, annotations);
            assert.isFalse(listed.some((annotation) => 'callout' in annotation));
            const read = yield* readWithQpdf(saved);
            const readEntry = (index: number, ...path: readonly string[]) => read('pages', 0, 'object', '/Annots', index, ...path);
            assert.deepStrictEqual([readEntry(0, '/C'), readEntry(0, '/IC'), readEntry(0, '/BS', '/D'), readEntry(1, '/L'), readEntry(1, '/LE'), readEntry(2, '/Rect'), readEntry(2, '/Q')], [[1, 0, 0], [0, 1, 0], [4, 2], [40, 592, 220, 592], ['/None', '/ClosedArrow'], [50, 496, 230, 532], 1]);
        }),
    );

    it.effect(
        'keeps the points of a callout line on a page turned and cropped',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 400, height: 300 });
            yield* document.use('crop', (pdf) => {
                pdf.findPage(0).put('CropBox', [50, 20, 350, 270]);
                pdf.findPage(0).put('Rotate', 90);
            });
            const page = yield* document.page(0);
            const line = [Point.of(10, 20), Point.of(60, 45), Point.of(110, 45)] as const;
            yield* Annotation.add(page, Annotation.cases.FreeText.make({ rect: Box.make({ x: 110, y: 30, width: 80, height: 30 }), contents: 'Weld', intent: 'FreeTextCallout', callout: { line, style: 'OpenArrow' } }));
            const [listed] = yield* Annotation.list(page);
            const coordinates = (yield* readWithQpdf(document))('pages', 0, 'object', '/Annots', 0, '/CL');
            assert.containSubset(listed, { callout: { line, style: 'OpenArrow' } });
            assert.deepStrictEqual(coordinates, [70, 30, 95, 80, 95, 130]);
        }),
    );

    it.effect(
        'removes the annotations a predicate picks and counts them',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const page = yield* document.page(0);
            yield* Effect.forEach(['Keep', 'Drop', 'Drop'], (contents) => Annotation.add(page, Annotation.cases.Square.make({ rect: Box.make({ x: 50, y: 50, width: 20, height: 20 }), contents })));
            const removed = yield* Annotation.remove(page, ({ contents }) => contents === 'Drop');
            const remaining = yield* Annotation.list(page);
            assert.deepStrictEqual([removed, remaining.map(({ contents }) => contents)], [2, ['Keep']]);
        }),
    );

    it.effect(
        'flattens annotations into page text',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const page = yield* document.page(0);
            yield* Annotation.add(page, Annotation.cases.FreeText.make({ rect: Box.make({ x: 50, y: 260, width: 180, height: 36 }), contents: 'Inline note', defaultAppearance: { font: 'Helv', size: 12, color: [0] } }));
            yield* Annotation.flatten(document);
            const flattened = yield* PdfDocument.open(yield* document.save());
            assert.deepStrictEqual([yield* Effect.flatMap(flattened.page(0), Annotation.list), yield* pageTexts(flattened)], [[], ['Inline note']]);
        }),
    );

    it.effect(
        'redacts text inside the areas given, and under the marks of the file once none are',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['SECRET', 'MARKED', 'KEPT'] });
            const page = yield* document.page(0);
            const row = (index: number) => Box.make({ x: 60, y: 55 + 24 * index, width: 200, height: 20 });
            yield* Annotation.add(page, Annotation.cases.Redact.make({ rect: row(1), quads: [Quad.fromBox(row(1))] }));
            yield* Annotation.redact(page, { areas: [row(0)], text: 'Remove' });
            const textsOutside = yield* pageTexts(document);
            yield* Annotation.redact(page, { text: 'Remove' });
            const readable = new TextDecoder('latin1').decode(yield* document.save({ streams: 'decompressed' }));
            assert.deepStrictEqual([textsOutside.map((text) => text.split(/\s+/v)), yield* pageTexts(document), ['SECRET', 'MARKED', 'KEPT'].map((word) => readable.includes(word)), yield* Annotation.list(page)], [[['MARKED', 'KEPT']], ['KEPT'], [false, false, true], []]);
        }),
    );

    it.effect.each([
        { name: 'over', stamping: {}, expected: [0, 0, 255] },
        { name: 'behind', stamping: { behind: true }, expected: [255, 0, 0] },
        { name: 'half opaque over', stamping: { opacity: 0.5 }, expected: [127.5, 0, 127.5] },
    ])(
        'stamps an image $name page content',
        Effect.fnUntraced(function* ({ stamping, expected }) {
            const document = yield* samplePdf({ width: 20, height: 20, draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 20, height: 20, color: rgb(1, 0, 0) }) });
            yield* Annotation.stamp(document, [0], { content: Annotation.StampContent.cases.Image.make({ bytes: new TextEncoder().encode('P3 1 1 255 0 0 255 ') }), placement: Box.make({ x: 5, y: 5, width: 10, height: 10 }), ...stamping });
            const { data } = yield* Effect.flatMap(document.page(0), (page) => Raster.render(page, { resolution: 72 }));
            const center = (10 * 20 + 10) * 4;
            expected.forEach((channel, offset) => {
                assert.closeTo(data[center + offset] ?? Number.NaN, channel, 2);
            });
        }),
    );

    it.effect(
        'keeps earlier stamps beside a new one',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['Body'] });
            yield* Effect.forEach(['DRAFT', 'COPY'], (text, row) => Annotation.stamp(document, [0], { content: Annotation.StampContent.cases.Text.make({ text, font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 200 + 100 * row, width: 200, height: 60 }) }));
            yield* readWithQpdf(document);
            const [text = ''] = yield* pageTexts(document);
            assert.sameMembers(text.split(/\s+/v), ['Body', 'DRAFT', 'COPY']);
        }),
    );

    it.effect.each([
        { name: 'bytes that hold no image', content: Annotation.StampContent.cases.Image.make({ bytes: new Uint8Array([1, 2, 3, 4]) }), expected: { _tag: 'Malformed' } },
        { name: 'a font the engine does not hold', content: Annotation.StampContent.cases.Text.make({ text: 'X', font: 'NoSuchFont', size: 12 }), expected: { _tag: 'Missing' } },
        { name: 'bytes that hold no font', content: Annotation.StampContent.cases.Text.make({ text: 'X', font: 'Custom', size: 12, program: new Uint8Array([1, 2, 3, 4]) }), expected: { _tag: 'Malformed' } },
    ])(
        'refuses to stamp $name',
        Effect.fnUntraced(function* ({ content, expected }) {
            const document = yield* samplePdf({});
            const { reason } = yield* Effect.flip(Annotation.stamp(document, [0], { content, placement: Box.make({ x: 10, y: 10, width: 50, height: 50 }) }));
            assert.deepStrictEqual(reason, expected);
        }),
    );

    it.effect(
        'stamps a page of another document turned to its place, inside the layer named',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 100, height: 100 });
            const letterhead = yield* samplePdf({ width: 40, height: 20, draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 20, height: 20, color: rgb(0, 0, 1) }) });
            const { object } = yield* OptionalContent.create(document, { name: 'Letterhead' });
            yield* Annotation.stamp(document, [0], { content: Annotation.StampContent.cases.Page.make({ document: letterhead, index: 0 }), placement: Box.make({ x: 30, y: 40, width: 40, height: 20 }), angle: 90, group: object });
            const blue = Effect.fnUntraced(function* () {
                const { data } = yield* Effect.flatMap(document.page(0), (page) => Raster.render(page, { resolution: 72 }));
                return [
                    [50, 35],
                    [50, 65],
                ].map(([x = 0, y = 0]) => data[(y * 100 + x) * 4] === 0);
            });
            const beforeHiding = yield* blue();
            yield* OptionalContent.show(document, { object }, false);
            assert.deepStrictEqual(
                [beforeHiding, yield* blue()],
                [
                    [true, false],
                    [false, false],
                ],
            );
        }),
    );
});
