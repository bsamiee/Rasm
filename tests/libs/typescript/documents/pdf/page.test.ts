import { assert, describe, it } from '@effect/vitest';
import { TextLayout } from '@rasm/pdf/content/text-layout';
import { Box } from '@rasm/vector/primitives/box';
import { Effect } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('pages', () => {
    it.effect(
        'measures boxes from the top left corner of the crop box, as it writes them',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 612, height: 792 }, { width: 612, height: 792 });
            yield* document.use('boxes', (pdf) => {
                pdf.findPage(0).put('CropBox', [18, 72, 588, 772]);
                pdf.findPage(0).put('TrimBox', [36, 102, 556, 752]);
            });
            const page = yield* document.page(0);
            const { MediaBox, CropBox, TrimBox } = page.boundaries;
            assert.deepStrictEqual([MediaBox, CropBox, TrimBox, page.declaredBoundaries], [Box.make({ x: -18, y: -20, width: 612, height: 792 }), Box.make({ x: 0, y: 0, width: 570, height: 700 }), Box.make({ x: 18, y: 20, width: 520, height: 650 }), new Set(['MediaBox', 'CropBox', 'TrimBox'])]);
            yield* Effect.flatMap(document.page(1), (plain) => plain.setBoundaries({ CropBox: Box.make({ x: 18, y: 20, width: 570, height: 700 }), TrimBox: Box.make({ x: 36, y: 40, width: 520, height: 650 }) }));
            const read = yield* readWithQpdf(document);
            assert.deepStrictEqual(
                ['/CropBox', '/TrimBox', '/BleedBox'].map((box) => read('pages', 1, 'object', box)),
                [[18, 72, 588, 772], [36, 102, 556, 752], undefined],
            );
        }),
    );

    it.effect(
        'stays the same page as others are put before it and the document is written',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] });
            const page = yield* document.page(0);
            yield* document.insert({ width: 100, height: 100 }, 0);
            const places = [page.index, yield* Effect.map(document.page(0), ({ boundaries }) => boundaries.MediaBox.width)];
            yield* document.bytes;
            yield* page.rotate(90);
            const read = yield* readWithQpdf(document);
            assert.deepStrictEqual([places, page.index, [0, 1, 2].map((index) => read('pages', index, 'object', '/Rotate') ?? 0)], [[1, 100], 1, [0, 90, 0]]);
        }),
    );

    it.effect(
        'is missing once its document no longer holds it, before and after a write',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ lines: ['First'] }, { lines: ['Second'] });
            const pages = yield* Effect.all([document.page(0), document.page(1)]);
            yield* document.arrange([1]);
            const attempts = Effect.forEach(pages, (page) => Effect.forEach([page.rotate(90), page.paint(() => 'n'), TextLayout.of(page)], (work) => Effect.match(work, { onFailure: ({ reason }) => reason._tag, onSuccess: () => 'Done' })));
            const outcomes = [yield* attempts, yield* Effect.andThen(document.bytes, attempts)];
            const expected = [
                ['Missing', 'Missing', 'Missing'],
                ['Done', 'Done', 'Done'],
            ];
            assert.deepStrictEqual(outcomes, [expected, expected]);
        }),
    );

    it.effect(
        'turns from an inherited rotation within one full circle',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* document.use('rotation', (pdf) => {
                pdf.getTrailer().get('Root', 'Pages').put('Rotate', 180);
            });
            const inheritedRotation = yield* Effect.map(document.page(0), ({ rotation }) => rotation);
            yield* Effect.flatMap(document.page(0), (page) => page.rotate(270));
            assert.deepStrictEqual([inheritedRotation, (yield* readWithQpdf(document))('pages', 0, 'object', '/Rotate')], [180, 90]);
        }),
    );
});
