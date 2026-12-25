import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertNone, assertSome } from '@effect/vitest/utils';
import { PdfDocument } from '@rasm/pdf/document';
import { Attachment } from '@rasm/pdf/interchange/attachment';
import { ByteSize, DateTime, Effect, Option } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { readWithQpdf } from '#/read-with-qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const FIRST = { name: 'invoice.xml', mime: new MIMEType('application/xml'), bytes: new TextEncoder().encode('first'), created: DateTime.makeUnsafe('2026-04-01T10:20:30Z'), description: 'First invoice', relationship: 'Alternative', checksum: true } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('file attachments', () => {
    it.effect(
        'replaces an attachment of the same name',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const second = { ...FIRST, bytes: new TextEncoder().encode('second'), description: 'Second invoice', relationship: 'Data' } as const;
            yield* Attachment.add(document, FIRST);
            yield* Attachment.add(document, second);
            const bytes = yield* document.save();
            const saved = yield* PdfDocument.open(bytes);
            const read = yield* readWithQpdf(bytes);
            const [listed, ...others] = yield* Attachment.list(saved);
            assertDefined(listed);
            assert.deepStrictEqual([listed.size, others, yield* Attachment.read(saved, 'invoice.xml')], [ByteSize.bytes(second.bytes.length), [], second.bytes]);
            assert.deepStrictEqual([listed.description, listed.relationship, listed.created, listed.modified], [second.description, second.relationship, second.created, undefined]);
            assert.deepStrictEqual([read('attachments', 'invoice.xml', 'description'), read('attachments', 'invoice.xml', 'streams', '/F', 'mimetype'), read('trailer', '/Root', '/AF', 0, '/AFRelationship'), read('trailer', '/Root', '/AF', 1)], [second.description, 'application/xml', '/Data', undefined]);
        }),
    );

    it.effect(
        'writes the MD5 checksum of the bytes when asked',
        Effect.fnUntraced(function* () {
            const checksums = yield* Effect.forEach(
                [true, false],
                Effect.fnUntraced(function* (checksum) {
                    const document = yield* samplePdf({});
                    yield* Attachment.add(document, { ...FIRST, bytes: new TextEncoder().encode('abc'), checksum });
                    return (yield* readWithQpdf(document))('attachments', 'invoice.xml', 'streams', '/F', 'checksum');
                }),
            );
            assert.deepStrictEqual(checksums, ['900150983cd24fb0d6963f7d28e17f72', null]);
        }),
    );

    it.effect(
        'removes one attachment beside another',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* Attachment.add(document, FIRST);
            yield* Attachment.add(document, { ...FIRST, name: 'kept.xml' });
            yield* Attachment.remove(document, 'invoice.xml');
            const read = yield* readWithQpdf(document);
            assert.deepStrictEqual([(yield* Attachment.list(document)).map(({ name }) => name), read('trailer', '/Root', '/AF', 0, '/UF'), read('trailer', '/Root', '/AF', 1)], [['kept.xml'], 'u:kept.xml', undefined]);
        }),
    );

    it.effect(
        'opens a collection at an attachment until that attachment is removed',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            const opening = Attachment.Portfolio.make({ view: 'Tile', initial: 'invoice.xml' });
            assertNone(yield* Attachment.portfolio(document));
            yield* Attachment.add(document, FIRST);
            yield* Attachment.remove(document, 'invoice.xml');
            yield* Attachment.add(document, FIRST);
            yield* Attachment.setPortfolio(document, Option.some(opening));
            assertSome(yield* Attachment.portfolio(document), opening);
            yield* Attachment.remove(document, 'invoice.xml');
            assertSome(yield* Attachment.portfolio(document), Attachment.Portfolio.make({ view: 'Tile' }));
            yield* Attachment.setPortfolio(document, Option.none());
            assertNone(yield* Attachment.portfolio(document));
        }),
    );

    it.effect(
        'refuses a name the document does not hold',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf({});
            yield* Attachment.add(document, FIRST);
            const refusals = yield* Effect.all([Effect.flip(Attachment.read(document, 'absent.xml')), Effect.flip(Attachment.remove(document, 'absent.xml')), Effect.flip(Attachment.setPortfolio(document, Option.some(Attachment.Portfolio.make({ view: 'Tile', initial: 'absent.xml' }))))]);
            assert.deepStrictEqual(
                refusals.map(({ reason }) => reason._tag),
                ['Missing', 'Missing', 'Missing'],
            );
        }),
    );
});
