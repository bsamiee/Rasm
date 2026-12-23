import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Document } from '@rasm/pdf/document';
import { PdfError } from '@rasm/pdf/errors';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { DateTime, Effect, Schema } from 'effect';
import type { PDFDocument } from 'mupdf';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [OPERATIONS] ----------------------------------------------------------------------

const packet = (document: PDFDocument): string => new TextDecoder().decode(document.getTrailer().get('Root', 'Metadata').readStream().asUint8Array());

// --- [FIXTURES] ------------------------------------------------------------------------

const describedBy = Effect.fnUntraced(function* (xmp: string) {
    const document = yield* Document.open(yield* samplePdf({}));
    document
        .getTrailer()
        .get('Root')
        .put('Metadata', document.addStream(new TextEncoder().encode(xmp), { Type: 'Metadata', Subtype: 'XML' }));
    return document;
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('document metadata', () => {
    it.effect.prop(
        'writes dates to the second in the spelling of each store',
        { second: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4_102_444_799 })) },
        Effect.fnUntraced(function* ({ second }) {
            const instant = DateTime.makeUnsafe(second * 1000);
            const spelled = DateTime.formatIso(instant).replace('.000', '');
            const document = yield* Document.open(yield* samplePdf({}));
            yield* Metadata.write(document, { info: { CreationDate: DateTime.add(instant, { milliseconds: 400 }) } });
            assert.deepStrictEqual((yield* Metadata.read(document)).info.CreationDate, instant);
            assert.strictEqual(document.getTrailer().get('Info', 'CreationDate').asString(), `D:${spelled.replaceAll(/[\-:T]/gv, '')}`);
            assert.include(packet(document), `<xmp:CreateDate>${spelled}</xmp:CreateDate>`);
        }),
        { arbitrary: { runs: 8 } },
    );

    it.effect.each([
        { spelled: "D:20260615143000+02'00'", expected: '2026-06-15T12:30:00Z' },
        { spelled: "D:20260615073000-05'30", expected: '2026-06-15T13:00:00Z' },
        { spelled: 'D:20260615123000', expected: '2026-06-15T12:30:00Z' },
        { spelled: 'D:202606', expected: '2026-06-01T00:00:00Z' },
    ])(
        'reads $spelled as $expected',
        Effect.fnUntraced(function* ({ spelled, expected }) {
            const document = yield* Document.open(yield* samplePdf({}));
            const information = document.getTrailer().get('Info');
            information.put('CreationDate', document.newString(spelled));
            information.put('ModDate', document.newString('yesterday'));
            const { info } = yield* Metadata.read(document);
            assert.deepStrictEqual([info.CreationDate, info.ModDate], [DateTime.makeUnsafe(expected), undefined]);
        }),
    );

    it.effect(
        'writes titles, language, and claims while keeping a title in another language',
        Effect.fnUntraced(function* () {
            const document = yield* describedBy(
                '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title><rdf:Alt><rdf:li xml:lang="x-default">Old</rdf:li><rdf:li xml:lang="fr">Titre</rdf:li></rdf:Alt></dc:title></rdf:Description></rdf:RDF></x:xmpmeta>',
            );
            const info = { Title: 'New', Author: 'Writer', Subject: 'Spec', Keywords: 'pdf,xmp', Trapped: 'False' } as const;
            yield* Metadata.write(document, { info, language: new Intl.Locale('en-US'), displayTitle: true, claims: ['2b', 'ua1'] });
            const bytes = yield* Document.save(document);
            const saved = yield* Document.open(bytes);
            const read = yield* qpdf(bytes);
            const properties = yield* Metadata.read(saved);
            assert.containSubset(properties.info, info);
            assert.deepStrictEqual([properties.displayTitle, properties.claims], [true, ['2b', 'ua1']]);
            assertSome(properties.language, new Intl.Locale('en-US'));
            assert.deepStrictEqual([read('trailer', '/Info', '/Title'), read('trailer', '/Info', '/Trapped'), read('trailer', '/Root', '/Lang'), read('trailer', '/Root', '/ViewerPreferences', '/DisplayDocTitle')], ['u:New', '/False', 'u:en-US', true]);
            assert.match(packet(saved), /<rdf:li xml:lang="x-default">New<\/rdf:li><rdf:li xml:lang="fr">Titre<\/rdf:li>/v);
            assert.include(packet(saved), 'pdfaExtension:schemas');
        }),
    );

    it.effect(
        'mirrors a PDF/X claim into document information until it is withdrawn',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const mirrored = yield* Effect.forEach(
                [['2b', 'x4'], ['2b']] as const,
                Effect.fnUntraced(function* (claims) {
                    yield* Metadata.write(document, { claims });
                    const read = yield* qpdf(yield* Document.save(document));
                    return [(yield* Metadata.read(document)).claims, read('trailer', '/Info', '/GTS_PDFXVersion')];
                }),
            );
            assert.deepStrictEqual(mirrored, [
                [['2b', 'x4'], 'u:PDF/X-4'],
                [['2b'], undefined],
            ]);
        }),
    );

    it.effect(
        'calls a broken metadata packet malformed',
        Effect.fnUntraced(function* () {
            const error = yield* Metadata.read(yield* describedBy('<not-valid-xml')).pipe(Effect.flip);
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual(error.reason, { _tag: 'Malformed' });
        }),
    );
});
