import { assert, describe, it } from '@effect/vitest';
import { Document } from '@rasm/pdf/document';
import { Marks } from '@rasm/pdf/prepress/marks';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Result } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe("printer's marks", () => {
    it.effect(
        'insets the trim from a shifted media box and draws artifacts in registration color',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ width: 250, height: 180 }));
            document.getTrailer().get('Root').put('MarkInfo', { Marked: true });
            document.findPage(0).put('MediaBox', [10, 20, 260, 200]);
            yield* Marks.add(document, { bleed: 9, crop: true, registration: true });
            const read = yield* qpdf(yield* Document.save(document));
            const registration = ['pages', 0, 'object', '/Resources', '/ColorSpace', '/CSReg'] as const;
            const contents = document.findPage(0).get('Contents');
            const marks = new TextDecoder().decode(
                contents
                    .get(contents.length - 1)
                    .readStream()
                    .asUint8Array(),
            );
            assert.deepStrictEqual(
                [read('pages', 0, 'object', '/TrimBox'), read('pages', 0, 'object', '/BleedBox')],
                [
                    [19, 29, 251, 191],
                    [10, 20, 260, 200],
                ],
            );
            assert.deepStrictEqual([read(...registration, 0), read(...registration, 1)], ['/Separation', '/All']);
            assert.match(marks, /^\s*Q\s+q 1 0 0 1 10 20 cm\s+\/Artifact .*BDC/v);
        }),
    );

    it.effect(
        'keeps the trim a page already states',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ width: 250, height: 180 }));
            document.findPage(0).put('TrimBox', [12, 12, 238, 168]);
            yield* Marks.add(document, { bleed: 9, crop: true });
            assert.deepStrictEqual((yield* qpdf(yield* Document.save(document)))('pages', 0, 'object', '/TrimBox'), [12, 12, 238, 168]);
        }),
    );

    it.effect(
        'leaves registration color out of a document bound for an RGB output',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({ width: 250, height: 180 }));
            document
                .getTrailer()
                .get('Root')
                .put('OutputIntents', [{ Type: 'OutputIntent', S: 'GTS_PDFA1', DestOutputProfile: document.addStream(new Uint8Array([0]), { N: 3 }) }]);
            yield* Marks.add(document, { bleed: 9, crop: true, registration: true });
            assert.isUndefined((yield* qpdf(yield* Document.save(document)))('pages', 0, 'object', '/Resources', '/ColorSpace', '/CSReg'));
        }),
    );

    it.effect(
        'refuses a page with neither a trim nor a bleed to derive it from',
        Effect.fnUntraced(function* () {
            const error = yield* Marks.add(yield* Document.open(yield* samplePdf({})), { crop: true }).pipe(Effect.flip);
            assert.deepStrictEqual(error.reason, { _tag: 'Missing' });
        }),
    );

    it('refuses a bleed that leaves no trim', () => {
        assert.isTrue(Result.isFailure(Marks.boxes(Box.make({ x: 0, y: 0, width: 220, height: 160 }), { bleed: 80 })));
    });
});
