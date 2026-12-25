import { assert, describe, it } from '@effect/vitest';
import { PrinterMarks } from '@rasm/pdf/prepress/printer-marks';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Result } from 'effect';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

const MEDIA = Box.make({ x: 10, y: 20, width: 220, height: 160 });

// --- [TESTS] ---------------------------------------------------------------------------

describe("printer's marks", () => {
    it.effect(
        'insets the trim from a shifted media box and draws artifacts in registration color',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 250, height: 180 });
            yield* document.use('sheet', (pdf) => {
                pdf.getTrailer().get('Root').put('MarkInfo', { Marked: true });
                pdf.findPage(0).put('MediaBox', [10, 20, 260, 200]);
            });
            yield* new PrinterMarks({ bleed: 9, crop: true, registration: true }).add(document);
            const read = yield* readWithQpdf(document);
            const registration = ['pages', 0, 'object', '/Resources', '/ColorSpace', '/ColorSpace0'] as const;
            const marks = yield* document.use('marks', (pdf) => {
                const contents = pdf.findPage(0).get('Contents');
                return contents
                    .get(contents.length - 1)
                    .readStream()
                    .asString();
            });
            assert.deepStrictEqual(
                [read('pages', 0, 'object', '/TrimBox'), read('pages', 0, 'object', '/BleedBox')],
                [
                    [19, 29, 251, 191],
                    [10, 20, 260, 200],
                ],
            );
            assert.deepStrictEqual([read(...registration, 0), read(...registration, 1)], ['/Separation', '/All']);
            assert.match(marks, /^\s*Q\s+q\s+1 0 0 1 10 20 cm\s+\/Artifact .*BDC[\s\S]*\/ColorSpace0 /v);
        }),
    );

    it.effect(
        'keeps the trim a page already states',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 250, height: 180 });
            yield* document.use('trim', (pdf) => {
                pdf.findPage(0).put('TrimBox', [12, 12, 238, 168]);
            });
            yield* new PrinterMarks({ bleed: 9, crop: true }).add(document);
            assert.deepStrictEqual((yield* readWithQpdf(document))('pages', 0, 'object', '/TrimBox'), [12, 12, 238, 168]);
        }),
    );

    it.effect(
        'marks the chosen pages alone',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({}, {});
            yield* new PrinterMarks({ bleed: 9, crop: true }).add(document, [1]);
            const read = yield* readWithQpdf(document);
            assert.deepStrictEqual([read('pages', 0, 'object', '/TrimBox'), read('pages', 1, 'object', '/TrimBox')], [undefined, [9, 9, 603, 783]]);
        }),
    );

    it.effect(
        'leaves registration color out of a document bound for an RGB output',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 250, height: 180 });
            yield* document.use('intent', (pdf) => {
                pdf.getTrailer()
                    .get('Root')
                    .put('OutputIntents', [{ Type: 'OutputIntent', S: 'GTS_PDFA1', DestOutputProfile: pdf.addStream(new Uint8Array([0]), { N: 3 }) }]);
            });
            yield* new PrinterMarks({ bleed: 9, crop: true, registration: true }).add(document);
            assert.isUndefined((yield* readWithQpdf(document))('pages', 0, 'object', '/Resources', '/ColorSpace', '/ColorSpace0'));
        }),
    );

    it.effect(
        'refuses a page with neither a trim nor a bleed to derive it from',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Effect.flip(new PrinterMarks({ crop: true }).add(yield* samplePdf({})));
            assert.deepStrictEqual(reason, { _tag: 'Missing' });
        }),
    );

    it.for([
        { print: { bleed: 9, cropBox: [5, 5, 215, 155] }, BleedBox: { x: 10, y: 20, width: 220, height: 160 }, TrimBox: { x: 19, y: 29, width: 202, height: 142 } },
        { print: { trimBox: [20, 20, 200, 140], cropBox: [5, 5, 215, 155] }, BleedBox: { x: 15, y: 25, width: 210, height: 150 }, TrimBox: { x: 30, y: 40, width: 180, height: 120 } },
    ] as const)('places $print in its sheet, every box left out taking the crop box', ({ print, BleedBox, TrimBox }) => {
        const crop = Box.make({ x: 15, y: 25, width: 210, height: 150 });
        assert.deepStrictEqual(Result.getOrThrow(PrinterMarks.boundaries(MEDIA, print)), { MediaBox: MEDIA, CropBox: crop, BleedBox: Box.make(BleedBox), TrimBox: Box.make(TrimBox), ArtBox: crop });
    });

    it('refuses a bleed that leaves no trim', () => {
        const heights = [79, 80].map((bleed) => Result.match(PrinterMarks.boundaries(MEDIA, { bleed }), { onFailure: ({ reason }) => reason._tag, onSuccess: ({ TrimBox }) => TrimBox.height }));
        assert.deepStrictEqual(heights, [2, 'Invalid']);
    });
});
