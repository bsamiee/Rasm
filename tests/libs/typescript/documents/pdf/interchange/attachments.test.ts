import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertNone, assertSome } from '@effect/vitest/utils';
import { Document } from '@rasm/pdf/document';
import { Attachments } from '@rasm/pdf/interchange/attachments';
import { ByteSize, DateTime, Effect, Option } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [FIXTURES] ------------------------------------------------------------------------

const FIRST = { name: 'invoice.xml', media: new MIMEType('application/xml'), bytes: new TextEncoder().encode('first'), created: DateTime.makeUnsafe('2026-04-01T10:20:30Z'), description: 'First invoice', relationship: 'Alternative', checksum: true } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('file attachments', () => {
    it.effect(
        'replaces an attachment of the same name',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const second = { ...FIRST, bytes: new TextEncoder().encode('second'), description: 'Second invoice', relationship: 'Data' } as const;
            yield* Attachments.add(document, FIRST);
            yield* Attachments.add(document, second);
            const bytes = yield* Document.save(document);
            const saved = yield* Document.open(bytes);
            const read = yield* qpdf(bytes);
            const [listed, ...others] = yield* Attachments.list(saved);
            assertDefined(listed);
            assert.deepStrictEqual([listed.size, others, yield* Attachments.read(saved, 'invoice.xml')], [ByteSize.bytes(second.bytes.length), [], second.bytes]);
            assertSome(listed.description, second.description);
            assertSome(listed.relationship, second.relationship);
            assertSome(listed.created, second.created);
            assert.deepStrictEqual([read('attachments', 'invoice.xml', 'description'), read('attachments', 'invoice.xml', 'streams', '/F', 'mimetype'), read('trailer', '/Root', '/AF', 0, '/AFRelationship'), read('trailer', '/Root', '/AF', 1)], [second.description, 'application/xml', '/Data', undefined]);
        }),
    );

    it.effect(
        'writes the MD5 checksum of the bytes when asked',
        Effect.fnUntraced(function* () {
            const checksums = yield* Effect.forEach(
                [true, false],
                Effect.fnUntraced(function* (checksum) {
                    const document = yield* Document.open(yield* samplePdf({}));
                    yield* Attachments.add(document, { ...FIRST, bytes: new TextEncoder().encode('abc'), checksum });
                    return (yield* qpdf(yield* Document.save(document)))('attachments', 'invoice.xml', 'streams', '/F', 'checksum');
                }),
            );
            assert.deepStrictEqual(checksums, ['900150983cd24fb0d6963f7d28e17f72', null]);
        }),
    );

    it.effect(
        'removes one attachment beside another',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            yield* Attachments.add(document, FIRST);
            yield* Attachments.add(document, { ...FIRST, name: 'kept.xml' });
            yield* Attachments.remove(document, 'invoice.xml');
            const read = yield* qpdf(yield* Document.save(document));
            assert.deepStrictEqual([(yield* Attachments.list(document)).map(({ name }) => name), read('trailer', '/Root', '/AF', 0, '/UF'), read('trailer', '/Root', '/AF', 1)], [['kept.xml'], 'u:kept.xml', undefined]);
        }),
    );

    it.effect(
        'opens a collection at an attachment until that attachment is removed',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            const opening = Attachments.Collection.make({ view: 'Tile', initial: 'invoice.xml' });
            assertNone(yield* Attachments.collection(document));
            yield* Attachments.add(document, FIRST);
            yield* Attachments.setCollection(document, Option.some(opening));
            assertSome(yield* Attachments.collection(document), opening);
            yield* Attachments.remove(document, 'invoice.xml');
            assertSome(yield* Attachments.collection(document), Attachments.Collection.make({ view: 'Tile' }));
            yield* Attachments.setCollection(document, Option.none());
            assertNone(yield* Attachments.collection(document));
        }),
    );

    it.effect(
        'refuses a name the document does not hold',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf({}));
            yield* Attachments.add(document, FIRST);
            const refusals = yield* Effect.all([Effect.flip(Attachments.read(document, 'absent.xml')), Effect.flip(Attachments.remove(document, 'absent.xml')), Effect.flip(Attachments.setCollection(document, Option.some(Attachments.Collection.make({ view: 'Tile', initial: 'absent.xml' }))))]);
            assert.deepStrictEqual(
                refusals.map(({ _tag }) => _tag),
                refusals.map(() => 'NoSuchElementError'),
            );
        }),
    );
});
