import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { ConformanceReport } from '@rasm/pdf/conformance/report';
import { PdfDocument } from '@rasm/pdf/document';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { DateTime, Effect, Schema, Struct } from 'effect';
import { vi } from 'vitest';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [VALUES] --------------------------------------------------------------------------

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPacket = (document: PdfDocument) => document.use('packet', (pdf) => pdf.getTrailer().get('Root', 'Metadata').readStream().asString());

// --- [FIXTURES] ------------------------------------------------------------------------

const openWithXmp = Effect.fnUntraced(function* (xmp: string) {
    const document = yield* samplePdf({});
    yield* document.use('packet', (pdf) => {
        pdf.getTrailer()
            .get('Root')
            .put('Metadata', pdf.addStream(xmp, { Type: 'Metadata', Subtype: 'XML' }));
    });
    return document;
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('document metadata', () => {
    it.effect.prop(
        'writes dates to the second in the spelling of each store, in a runtime without Temporal as Cloudflare Workers are',
        { second: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4_102_444_799 })) },
        Effect.fnUntraced(function* ({ second }) {
            vi.stubGlobal('Temporal', undefined);
            const instant = DateTime.makeUnsafe(second * 1000);
            const spelled = DateTime.formatIso(instant).replace('.000', '');
            const document = yield* samplePdf({});
            yield* Metadata.write(document, { info: Struct.Record(['CreationDate', 'ModDate'], DateTime.add(instant, { milliseconds: 400 })), claims: ['vt1'] });
            assert.deepStrictEqual((yield* Metadata.read(document)).info.CreationDate, instant);
            assert.strictEqual(yield* document.use('date', (pdf) => pdf.getTrailer().get('Info', 'CreationDate').asString()), `D:${spelled.replaceAll(/[\-:T]/gv, '')}`);
            assert.includeMembers((yield* readPacket(document)).match(/<(?<name>[\w:]+)>[^<]+<\/\k<name>>/gv) ?? [], [`<xmp:CreateDate>${spelled}</xmp:CreateDate>`, `<pdfvtid:GTS_PDFVTModDate>${spelled}</pdfvtid:GTS_PDFVTModDate>`]);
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
            const document = yield* samplePdf({});
            yield* document.use('dates', (pdf) => {
                pdf.getTrailer().get('Info').put('CreationDate', pdf.newString(spelled));
                pdf.getTrailer().get('Info').put('ModDate', pdf.newString('yesterday'));
            });
            const { info } = yield* Metadata.read(document);
            assert.deepStrictEqual([info.CreationDate, info.ModDate], [DateTime.makeUnsafe(expected), undefined]);
        }),
    );

    it.effect(
        'writes titles, language, and claims while keeping a title in another language',
        Effect.fnUntraced(function* () {
            const document = yield* openWithXmp(
                '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title><rdf:Alt><rdf:li xml:lang="x-default">Old</rdf:li><rdf:li xml:lang="fr">Titre</rdf:li></rdf:Alt></dc:title></rdf:Description></rdf:RDF></x:xmpmeta>',
            );
            const info = { Title: 'New', Author: 'Writer', Subject: 'Spec', Keywords: 'pdf,xmp', Trapped: 'False' } as const;
            yield* Metadata.write(document, { info, language: new Intl.Locale('en-US'), displayTitle: true, claims: ['2b', 'ua1'] });
            const bytes = yield* document.save();
            const saved = yield* PdfDocument.open(bytes);
            const read = yield* readWithQpdf(bytes);
            const properties = yield* Metadata.read(saved);
            assert.containSubset(properties.info, info);
            assert.deepStrictEqual([properties.displayTitle, properties.claims], [true, ['2b', 'ua1']]);
            assertSome(properties.language, new Intl.Locale('en-US'));
            assert.deepStrictEqual([read('trailer', '/Info', '/Title'), read('trailer', '/Info', '/Trapped'), read('trailer', '/Root', '/Lang'), read('trailer', '/Root', '/ViewerPreferences', '/DisplayDocTitle')], ['u:New', '/False', 'u:en-US', true]);
            assert.match(yield* readPacket(saved), /<rdf:li xml:lang="x-default">New<\/rdf:li><rdf:li xml:lang="fr">Titre<\/rdf:li>/v);
        }),
    );

    it.effect(
        'mirrors a PDF/X claim into document information until it is withdrawn',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const mirrored = yield* Effect.forEach(
                [['2b', 'x4'], ['2b']] as const,
                Effect.fnUntraced(function* (claims) {
                    yield* Metadata.write(document, { claims });
                    const read = yield* readWithQpdf(document);
                    return [(yield* Metadata.read(document)).claims, read('trailer', '/Info', '/GTS_PDFXVersion'), read('trailer', '/Info', '/part')];
                }),
            );
            assert.deepStrictEqual(mirrored, [
                [['2b', 'x4'], 'u:PDF/X-4', undefined],
                [['2b'], undefined, undefined],
            ]);
        }),
    );

    it.effect(
        'describes the properties of claims beside those another program described, as PDF/A requires',
        Effect.fnUntraced(function* () {
            const { document } = yield* Effect.flatMap(samplePdf({}), (plain) => ConformanceReport.convert(plain, '2b'));
            const archived = yield* readPacket(document);
            yield* document.use('packet', (pdf) =>
                pdf
                    .getTrailer()
                    .get('Root', 'Metadata')
                    .writeStream(
                        archived.replace(
                            '</rdf:RDF>',
                            `<rdf:Description rdf:about="" xmlns:studio="http://example.org/studio/" studio:Job="A-17" xmlns:pdfaExtension="http://www.aiim.org/pdfa/ns/extension/" xmlns:pdfaSchema="http://www.aiim.org/pdfa/ns/schema#" xmlns:pdfaProperty="http://www.aiim.org/pdfa/ns/property#"><pdfaExtension:schemas><rdf:Bag><rdf:li rdf:parseType="Resource"><pdfaSchema:schema>Studio</pdfaSchema:schema><pdfaSchema:namespaceURI>http://example.org/studio/</pdfaSchema:namespaceURI><pdfaSchema:prefix>studio</pdfaSchema:prefix><pdfaSchema:property><rdf:Seq><rdf:li rdf:parseType="Resource"><pdfaProperty:name>Job</pdfaProperty:name><pdfaProperty:valueType>Text</pdfaProperty:valueType><pdfaProperty:category>external</pdfaProperty:category><pdfaProperty:description>Job</pdfaProperty:description></rdf:li></rdf:Seq></pdfaSchema:property></rdf:li></rdf:Bag></pdfaExtension:schemas></rdf:Description></rdf:RDF>`,
                        ),
                    ),
            );
            yield* Metadata.write(document, { claims: ['2b', 'ua1', 'x4'] });
            const { findings } = yield* ConformanceReport.validate(document, '2b');
            assert.deepStrictEqual([(yield* readPacket(document)).includes('studio:Job'), findings], [true, []]);
        }),
    );

    it.effect(
        'prefers a packet written as attributes to document information, and withdraws its claim within the space it had',
        Effect.fnUntraced(function* () {
            const packed = `<?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:pdf="http://ns.adobe.com/pdf/1.3/" xmlns:pdfaid="http://www.aiim.org/pdfa/ns/id/" pdf:Producer="Stated" pdfaid:part="2" pdfaid:conformance="B"/></rdf:RDF></x:xmpmeta>${' '.repeat(200)}<?xpacket end="w"?>`;
            const document = yield* openWithXmp(packed);
            yield* document.use('producer', (pdf) => {
                pdf.getTrailer().get('Info').put('Producer', pdf.newString('Superseded'));
            });
            const before = yield* Metadata.read(document);
            yield* Metadata.write(document, { claims: [] });
            const after = yield* Metadata.read(document);
            assert.deepStrictEqual(
                [before, after].map(({ info, claims }) => [info.Producer, claims]),
                [
                    ['Stated', ['2b']],
                    ['Stated', []],
                ],
            );
            assert.lengthOf(yield* readPacket(document), packed.length);
        }),
    );

    it.effect(
        'calls a broken metadata packet malformed',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Effect.flip(Metadata.read(yield* openWithXmp('<not-valid-xml')));
            assert.deepStrictEqual(reason, { _tag: 'Malformed' });
        }),
    );
});
