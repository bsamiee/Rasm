import { Array, ByteSize, Cause, DateTime, Effect, Option, Record, Schema, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { MIMEType } from 'whatwg-mimetype';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const VIEWS = { Details: 'D', Tile: 'T', Hidden: 'H' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Relationship = Schema.Literals(['Source', 'Data', 'Alternative', 'Supplement', 'EncryptedPayload', 'FormData', 'Schema', 'Unspecified']);

class Attachment extends Schema.Opaque<Attachment>()(
    Schema.Struct({
        name: Schema.String,
        media: Schema.Option(Schema.instanceOf(MIMEType)),
        size: Schema.ByteSize,
        created: Schema.Option(Schema.DateTimeUtc),
        modified: Schema.Option(Schema.DateTimeUtc),
        description: Schema.Option(Schema.String),
        relationship: Schema.Option(Relationship),
    }),
) {}

class Source extends Schema.Opaque<Source>()(
    Schema.Struct({
        name: Schema.String,
        media: Schema.instanceOf(MIMEType),
        bytes: Schema.Uint8Array,
        created: Schema.optionalKey(Schema.DateTimeUtc),
        modified: Schema.optionalKey(Schema.DateTimeUtc),
        description: Schema.optionalKey(Schema.String),
        relationship: Schema.optionalKey(Relationship),
        checksum: Schema.optionalKey(Schema.Boolean),
    }),
) {}

class Collection extends Schema.Opaque<Collection>()(Schema.Struct({ view: Schema.Literals(Struct.keys(VIEWS)), initial: Schema.optionalKey(Schema.String) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRelationship = Schema.decodeUnknownOption(Relationship);

const undated = (instant: DateTime.Utc | undefined): Date =>
    Option.fromUndefinedOr(instant).pipe(
        Option.getOrElse(() => DateTime.subtract(DateTime.makeUnsafe(0), { seconds: 1 })),
        DateTime.toDateUtc,
    );

const find = (document: PDFDocument, name: string): Effect.Effect<PDFObject, PdfError | Cause.NoSuchElementError> =>
    Effect.try({ try: () => Record.get(document.getEmbeddedFiles(), name), catch: PdfError.from(ENGINE, `attachment ${name}`) }).pipe(Effect.flatMap((found) => Effect.fromOption(found, () => new Cause.NoSuchElementError(`attachment ${name} absent from the document`))));

const withdraw = (document: PDFDocument, specification: PDFObject, name: string): void => {
    const catalog = document.getTrailer().get('Root');
    Array.match(
        PdfObject.elements(catalog.get('AF')).filter((file) => file.asIndirect() !== specification.asIndirect()),
        {
            onEmpty: () => {
                catalog.delete('AF');
            },
            onNonEmpty: (kept) => {
                catalog.put('AF', kept);
            },
        },
    );
    [catalog.get('Collection')]
        .filter((collection) => Option.contains(PdfObject.text(collection.get('D')), name))
        .forEach((collection) => {
            collection.delete('D');
        });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Attachments = {
    Relationship,
    Attachment,
    Source,
    Collection,
    list: Effect.fn('Attachments.list')(function* (document: PDFDocument) {
        return yield* Effect.try({
            try: () =>
                Record.toEntries(document.getEmbeddedFiles()).flatMap(([name, specification]) =>
                    Option.firstSomeOf(['UF', 'F'].map((key) => PdfObject.present(specification.get('EF', key)).pipe(Option.filter((stream) => stream.isStream())))).pipe(
                        Option.map((stream) => {
                            const { mimetype, creationDate, modificationDate } = document.getFilespecParams(specification);
                            const dated = (key: string, date: Date) => PdfObject.present(stream.get('Params', key)).pipe(Option.map(() => DateTime.fromDateUnsafe(date)));
                            return Attachment.make({
                                name,
                                media: Option.fromNullOr(MIMEType.parse(mimetype)),
                                size: PdfObject.present(stream.get('Params', 'Size')).pipe(
                                    Option.filter((size) => size.isNumber()),
                                    Option.match({ onNone: () => stream.readStream().getLength(), onSome: (size) => size.asNumber() }),
                                    ByteSize.bytes,
                                ),
                                created: dated('CreationDate', creationDate),
                                modified: dated('ModDate', modificationDate),
                                description: PdfObject.text(specification.get('Desc')),
                                relationship: PdfObject.named(specification.get('AFRelationship')).pipe(Option.flatMap(decodeRelationship)),
                            });
                        }),
                        Option.toArray,
                    ),
                ),
            catch: PdfError.from(ENGINE, 'attachments'),
        });
    }),
    add: Effect.fn('Attachments.add')(function* (document: PDFDocument, { name, media, bytes, created, modified, description, relationship, checksum }: Source) {
        yield* Effect.try({
            try: () => {
                Option.toArray(Record.get(document.getEmbeddedFiles(), name)).forEach((replaced) => withdraw(document, replaced, name));
                const specification = document.addEmbeddedFile(name, media.essence, bytes, undated(created), undated(modified), checksum);
                Record.toEntries(
                    Record.getSomes({
                        Desc: Option.fromUndefinedOr(description).pipe(Option.map((text) => document.newString(text))),
                        AFRelationship: Option.fromUndefinedOr(relationship).pipe(Option.map((relation) => document.newName(relation))),
                    }),
                ).forEach(([key, value]) => {
                    specification.put(key, value);
                });
                Array.fromNullishOr(relationship).forEach(() => {
                    document
                        .getTrailer()
                        .get('Root')
                        .put('AF', [...PdfObject.elements(document.getTrailer().get('Root', 'AF')), specification]);
                });
                document.insertEmbeddedFile(name, specification);
            },
            catch: PdfError.from(ENGINE, `attachment ${name}`),
        });
    }),
    read: Effect.fn('Attachments.read')(function* (document: PDFDocument, name: string) {
        const specification = yield* find(document, name);
        const contents = yield* Effect.try({ try: () => document.getEmbeddedFileContents(specification), catch: PdfError.from(ENGINE, `attachment ${name}`) });
        return yield* Effect.fromNullishOr(contents).pipe(Effect.mapBoth({ onFailure: PdfError.from({ _tag: 'Missing' }, `attachment ${name} contents`), onSuccess: (buffer) => buffer.asUint8Array().slice() }));
    }),
    remove: Effect.fn('Attachments.remove')(function* (document: PDFDocument, name: string) {
        const specification = yield* find(document, name);
        yield* Effect.try({
            try: () => {
                withdraw(document, specification, name);
                document.deleteEmbeddedFile(name);
            },
            catch: PdfError.from(ENGINE, `attachment ${name}`),
        });
    }),
    collection: Effect.fn('Attachments.collection')(function* (document: PDFDocument) {
        return yield* Effect.try({
            try: () =>
                PdfObject.present(document.getTrailer().get('Root', 'Collection')).pipe(
                    Option.filter((collection) => collection.isDictionary()),
                    Option.map((collection) =>
                        Collection.make({
                            view: Record.findFirst(VIEWS, (code) => code === collection.get('View').asName()).pipe(
                                Option.map(([view]) => view),
                                Option.getOrElse(() => 'Details' as const),
                            ),
                            ...PdfObject.text(collection.get('D')).pipe(
                                Option.map((initial) => ({ initial })),
                                Option.getOrUndefined,
                            ),
                        }),
                    ),
                ),
            catch: PdfError.from(ENGINE, 'portfolio collection'),
        });
    }),
    setCollection: Effect.fn('Attachments.setCollection')(function* (document: PDFDocument, collection: Option.Option<Collection>) {
        yield* Effect.forEach(
            collection.pipe(
                Option.flatMap(({ initial }) => Option.fromUndefinedOr(initial)),
                Option.toArray,
            ),
            (initial) => Effect.asVoid(find(document, initial)),
            { discard: true },
        );
        yield* Effect.try({
            try: () => {
                const catalog = document.getTrailer().get('Root');
                Option.match(collection, {
                    onNone: () => {
                        catalog.delete('Collection');
                    },
                    onSome: ({ view, initial }) => {
                        catalog.put('Collection', { Type: document.newName('Collection'), View: document.newName(VIEWS[view]), ...Record.getSomes({ D: Option.fromUndefinedOr(initial).pipe(Option.map((text) => document.newString(text))) }) });
                    },
                });
            },
            catch: PdfError.from(ENGINE, 'portfolio collection'),
        });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Attachments };
