import { assert, describe, it } from '@effect/vitest';
import { Text } from '@rasm/pdf/content/text';
import { Document } from '@rasm/pdf/document';
import { PdfError } from '@rasm/pdf/errors';
import { Distiller } from '@rasm/pdf/prepress/distiller';
import { Effect } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('PDF distillation', () => {
    it.effect.each([1.4, 1.7] as const)(
        'writes PDF %s and keeps the text',
        Effect.fnUntraced(function* (CompatibilityLevel) {
            const distilled = yield* Distiller.distill(yield* samplePdf({ lines: ['Distill me'] }), { CompatibilityLevel, PDFSETTINGS: 'prepress' });
            yield* qpdf(distilled);
            const text = (yield* Text.extract({ document: yield* Document.open(distilled), index: 0 })).text();
            assert.deepStrictEqual([new TextDecoder('latin1').decode(distilled.subarray(0, 8)), text.trim()], [`%PDF-${CompatibilityLevel}`, 'Distill me']);
        }),
    );

    it.effect(
        'refuses a tagged document, whose tags Ghostscript would drop',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            document.getTrailer().get('Root').put('MarkInfo', { Marked: true });
            const error = yield* Distiller.distill(yield* Document.save(document), {}).pipe(Effect.flip);
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual(error.reason, { _tag: 'Unsupported', engine: 'ghostscript' });
        }),
    );

    it.effect(
        'refuses an output profile beside an output intent, which carries its own',
        Effect.fnUntraced(function* () {
            const profile = new Uint8Array([1, 2, 3]);
            const error = yield* Distiller.distill(yield* samplePdf({}), { OutputICCProfile: profile, OutputIntent: { standard: '2b', DestOutputProfile: profile, OutputConditionIdentifier: 'sRGB' } }).pipe(Effect.flip);
            assert.strictEqual(error._tag, 'SchemaError');
        }),
    );
});
