import { assert, describe, it } from '@effect/vitest';
import { ConformanceReport } from '@rasm/pdf/conformance/report';
import { PageInventory } from '@rasm/pdf/content/page-inventory';
import { distill } from '@rasm/pdf/prepress/distill';
import { Effect, Record } from 'effect';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('distilling', () => {
    it.effect(
        'writes the version asked for from a document or from PostScript, and keeps the text',
        Effect.fnUntraced(function* () {
            const postScript = new TextEncoder().encode('%!PS\n/Helvetica findfont 24 scalefont setfont 72 700 moveto (Distill me) show showpage');
            const distilled = yield* Effect.all([Effect.flatMap(samplePdf({ lines: ['Distill me'] }), (document) => distill(document, { version: 1.4, preset: 'prepress' })), distill({ postScript }, { version: 1.7 })]);
            const outcomes = yield* Effect.forEach(
                distilled,
                Effect.fnUntraced(function* (document) {
                    const bytes = yield* document.bytes;
                    yield* readWithQpdf(bytes);
                    return [new TextDecoder('latin1').decode(bytes.subarray(0, 8)), ...(yield* pageTexts(document))];
                }),
            );
            assert.deepStrictEqual(outcomes, [
                ['%PDF-1.4', 'Distill me'],
                ['%PDF-1.7', 'Distill me'],
            ]);
        }),
    );

    it.effect(
        'converts colors and lowers images to the resolution asked for',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({ width: 72, height: 72 });
            yield* document.use('image', (pdf) => {
                const image = pdf.addStream(
                    Uint8Array.from({ length: 200 * 200 * 3 }, (_, index) => index),
                    { Type: 'XObject', Subtype: 'Image', Width: 200, Height: 200, ColorSpace: 'DeviceRGB', BitsPerComponent: 8 },
                );
                pdf.findPage(0).put('Resources', { XObject: { Im0: image } });
                pdf.findPage(0).put('Contents', pdf.addStream('72 0 0 72 0 0 cm /Im0 Do', {}));
            });
            const distilled = yield* distill(document, { colorConversion: 'Gray', images: { gray: { downsample: true, method: 'Average', resolution: 72 } } });
            const { images } = yield* Effect.flatMap(distilled.page(0), PageInventory.of);
            assert.deepStrictEqual(
                images.map(({ width, height, components }) => ({ width, height, components })),
                [{ width: 72, height: 72, components: 1 }],
            );
        }),
    );

    it.effect(
        'writes an archive a validator accepts for an output intent',
        Effect.fnUntraced(function* () {
            const plain = yield* samplePdf({ lines: ['Archive'] });
            const { document } = yield* ConformanceReport.convert(plain, '2b');
            const profile = yield* document.use('profile', (pdf, _, own) =>
                own(pdf.getTrailer().get('Root', 'OutputIntents', 0, 'DestOutputProfile').readStream())
                    .asUint8Array()
                    .slice(),
            );
            const distilled = yield* distill(plain, { colorConversion: 'RGB', output: { standard: '2b', profile, identifier: 'sRGB IEC61966-2.1' } });
            const { findings } = yield* ConformanceReport.validate(distilled, '2b');
            assert.deepStrictEqual(findings, []);
        }),
    );

    it.effect.each([
        { name: 'marked as tagged', entries: { MarkInfo: { Marked: true } } },
        { name: 'holding a structure tree', entries: { StructTreeRoot: { Type: 'StructTreeRoot' } } },
    ])(
        'refuses a document $name, whose tags Ghostscript would drop',
        Effect.fnUntraced(function* ({ entries }) {
            const document = yield* samplePdf({});
            yield* document.use('tags', (pdf) => {
                Record.toEntries<string, unknown>(entries).forEach(([key, value]) => {
                    pdf.getTrailer().get('Root').put(key, value);
                });
            });
            const { reason } = yield* Effect.flip(distill(document));
            assert.deepStrictEqual(reason, { _tag: 'Unsupported', engine: 'ghostscript' });
        }),
    );
});
