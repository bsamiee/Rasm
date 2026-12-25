import { assert, describe, it } from '@effect/vitest';
import { PdfDocument } from '@rasm/pdf/document';
import { Destination } from '@rasm/pdf/interactive/destination';
import { OutlineItem } from '@rasm/pdf/interactive/outline-item';
import { Effect } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const toPage = (page: number) => Destination.cases.Internal.make({ page, view: Destination.View.cases.Fit.make({}) });

// --- [TESTS] ---------------------------------------------------------------------------

describe('document outline', () => {
    it.effect(
        'writes an outline over the one a document holds',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({}, {});
            yield* OutlineItem.write(document, [OutlineItem.make({ title: 'Former', open: false, children: [] })]);
            const outline = [
                OutlineItem.make({ title: 'Cover', destination: toPage(0), open: true, children: [OutlineItem.make({ title: 'Chapter', destination: toPage(1), open: false, children: [OutlineItem.make({ title: 'Section', open: false, children: [] })] })] }),
                OutlineItem.make({ title: 'Reference', destination: Destination.cases.External.make({ uri: new URL('https://example.com/spec') }), open: false, children: [] }),
            ];
            yield* OutlineItem.write(document, outline);
            const bytes = yield* document.save();
            const read = yield* readWithQpdf(bytes);
            assert.deepStrictEqual(yield* Effect.flatMap(PdfDocument.open(bytes), OutlineItem.read), outline);
            assert.deepStrictEqual(
                [
                    ['outlines', 0],
                    ['outlines', 0, 'kids', 0],
                    ['outlines', 1],
                    ['outlines', 2],
                ].map((path) => [read(...path, 'title'), read(...path, 'destpageposfrom1')]),
                [
                    ['Cover', 1],
                    ['Chapter', 2],
                    ['Reference', null],
                    [undefined, undefined],
                ],
            );
        }),
    );

    it.effect(
        'refuses a page the document lacks and keeps its outline until emptied',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const outline = [OutlineItem.make({ title: 'Held', open: false, children: [] })];
            yield* OutlineItem.write(document, outline);
            const beyond = OutlineItem.make({ title: 'Parent', open: true, children: [OutlineItem.make({ title: 'Beyond', destination: toPage(1), open: false, children: [] })] });
            const { reason } = yield* Effect.flip(OutlineItem.write(document, [beyond]));
            assert.deepStrictEqual([reason, yield* OutlineItem.read(document)], [{ _tag: 'Missing' }, outline]);
            yield* OutlineItem.write(document, []);
            assert.deepStrictEqual(yield* OutlineItem.read(document), []);
        }),
    );
});
