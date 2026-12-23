import { assert, describe, it } from '@effect/vitest';
import { rgb } from '@libpdf/core';
import { Raster } from '@rasm/pdf/content/raster';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { PdfError } from '@rasm/pdf/errors';
import { Annotations } from '@rasm/pdf/interactive/annotations';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Effect } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('page annotations', () => {
    it.effect(
        'reads back every property written to an annotation',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const annotations = [
                Annotations.Annotation.cases.Square.make({ rect: Box.make({ x: 50, y: 50, width: 120, height: 60 }), contents: 'Box', author: 'Reviewer', color: [1, 0, 0], interior: [0, 1, 0], border: { width: 2, style: 'Dashed', dashes: [4, 2] } }),
                Annotations.Annotation.cases.Line.make({ line: [Point.of(40, 200), Point.of(220, 200)], endings: { start: 'None', end: 'ClosedArrow' }, intent: 'LineArrow', contents: 'Arrow' }),
                Annotations.Annotation.cases.FreeText.make({ rect: Box.make({ x: 50, y: 260, width: 180, height: 36 }), contents: 'Note', appearance: { font: 'Helv', size: 12, color: [0, 0, 1] }, justification: 'Center' }),
            ];
            yield* Effect.forEach(annotations, (annotation) => Annotations.add(document, { page: 0 }, annotation));
            const saved = yield* Document.save(document);
            const listed = yield* Annotations.list(yield* Document.open(saved), 0);
            assert.containSubset(listed, annotations);
            assert.isFalse(listed.some((annotation) => 'callout' in annotation));
            const read = yield* qpdf(saved);
            const written = (index: number, ...path: readonly string[]) => read('pages', 0, 'object', '/Annots', index, ...path);
            assert.deepStrictEqual([written(0, '/C'), written(0, '/IC'), written(0, '/BS', '/D'), written(1, '/L'), written(1, '/LE'), written(2, '/Rect'), written(2, '/Q')], [[1, 0, 0], [0, 1, 0], [4, 2], [40, 592, 220, 592], ['/None', '/ClosedArrow'], [50, 496, 230, 532], 1]);
        }),
    );

    it.effect(
        'removes the annotations a predicate picks and counts them',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            yield* Effect.forEach(['Keep', 'Drop', 'Drop'], (contents) => Annotations.add(document, { page: 0 }, Annotations.Annotation.cases.Square.make({ rect: Box.make({ x: 50, y: 50, width: 20, height: 20 }), contents })));
            const removed = yield* Annotations.remove(document, 0, ({ contents }) => contents === 'Drop');
            const kept = yield* Annotations.list(document, 0);
            assert.deepStrictEqual([removed, kept.map(({ contents }) => contents)], [2, ['Keep']]);
        }),
    );

    it.effect(
        'flattens annotations into page text',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            yield* Annotations.add(document, { page: 0 }, Annotations.Annotation.cases.FreeText.make({ rect: Box.make({ x: 50, y: 260, width: 180, height: 36 }), contents: 'Inline note', appearance: { font: 'Helv', size: 12, color: [0] } }));
            yield* Annotations.flatten(document, { annotations: true });
            const flattened = yield* Document.open(yield* Document.save(document));
            const layout = yield* Text.extract({ document: flattened, index: 0 });
            assert.deepStrictEqual([yield* Annotations.list(flattened, 0), layout.text().trim()], [[], 'Inline note']);
        }),
    );

    it.effect(
        'redacts text inside the areas alone',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['SECRET', 'KEPT'] }));
            yield* Annotations.redact(document, 0, { areas: [Box.make({ x: 60, y: 55, width: 200, height: 24 })], text: 'Remove' });
            const redacted = yield* Document.open(yield* Document.save(document));
            assert.strictEqual((yield* Text.extract({ document: redacted, index: 0 })).text().trim(), 'KEPT');
        }),
    );

    it.effect.each([
        { name: 'over', stamping: {}, expected: [0, 0, 255] },
        { name: 'behind', stamping: { behind: true }, expected: [255, 0, 0] },
        { name: 'half opaque over', stamping: { opacity: 0.5 }, expected: [127.5, 0, 127.5] },
    ])(
        'stamps an image $name page content',
        Effect.fnUntraced(function* ({ stamping, expected }) {
            const document = yield* Document.open(yield* samplePdf({ width: 20, height: 20, draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 20, height: 20, color: rgb(1, 0, 0) }) }));
            yield* Annotations.stamp(document, [0], { content: Annotations.Content.cases.Image.make({ bytes: new TextEncoder().encode('P3 1 1 255 0 0 255 ') }), placement: Box.make({ x: 5, y: 5, width: 10, height: 10 }), ...stamping });
            const { data } = yield* Raster.render({ document, index: 0 }, { resolution: 72, colorSpace: 'RGB', alpha: true }).pipe(Effect.flatMap((pixmap) => Raster.bitmap(pixmap)));
            const center = (10 * 20 + 10) * 4;
            expected.forEach((channel, offset) => {
                assert.closeTo(data[center + offset] ?? Number.NaN, channel, 2);
            });
        }),
    );

    it.effect(
        'keeps earlier stamps beside a new one',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ lines: ['Body'] }));
            yield* Effect.forEach(['DRAFT', 'COPY'], (text, row) => Annotations.stamp(document, [0], { content: Annotations.Content.cases.Text.make({ text, font: 'Helvetica', size: 24 }), placement: Box.make({ x: 72, y: 200 + 100 * row, width: 200, height: 60 }) }));
            const stamped = yield* Document.save(document);
            yield* qpdf(stamped);
            const layout = yield* Text.extract({ document: yield* Document.open(stamped), index: 0 });
            assert.sameMembers(
                layout.words().map(({ text }) => text),
                ['Body', 'DRAFT', 'COPY'],
            );
        }),
    );

    it.effect.each([
        { name: 'bytes that hold no image', content: Annotations.Content.cases.Image.make({ bytes: new Uint8Array([1, 2, 3, 4]) }), expected: { _tag: 'Malformed' } },
        { name: 'a font the engine does not hold', content: Annotations.Content.cases.Text.make({ text: 'X', font: 'NoSuchFont', size: 12 }), expected: { _tag: 'Missing' } },
        { name: 'bytes that hold no font', content: Annotations.Content.cases.Text.make({ text: 'X', font: 'Custom', size: 12, program: new Uint8Array([1, 2, 3, 4]) }), expected: { _tag: 'Malformed' } },
    ])(
        'refuses to stamp $name',
        Effect.fnUntraced(function* ({ content, expected }) {
            const document = yield* Document.open(yield* samplePdf({}));
            const error = yield* Annotations.stamp(document, [0], { content, placement: Box.make({ x: 10, y: 10, width: 50, height: 50 }) }).pipe(Effect.flip);
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual(error.reason, expected);
        }),
    );

    it.effect(
        'refuses to stamp on an empty placement',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const { _tag } = yield* Annotations.stamp(document, [0], { content: Annotations.Content.cases.Text.make({ text: 'X', font: 'Helvetica', size: 12 }), placement: Box.zero }).pipe(Effect.flip);
            assert.strictEqual(_tag, 'SchemaError');
        }),
    );
});
