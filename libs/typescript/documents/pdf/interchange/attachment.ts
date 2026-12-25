import { Array, ByteSize, DateTime, Effect, Option, Record, Schema, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { MIMEType } from 'whatwg-mimetype';
import type { PdfDocument } from '#/document';
import { PdfObject } from '#/engines/object';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const VIEWS = { Details: 'D', Tile: 'T', Hidden: 'H' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Relationship = Schema.Literals(['Source', 'Data', 'Alternative', 'Supplement', 'EncryptedPayload', 'FormData', 'Schema', 'Unspecified']);

const Described = { name: Schema.String, mime: Schema.instanceOf(MIMEType), created: Schema.optionalKey(Schema.DateTimeUtc), modified: Schema.optionalKey(Schema.DateTimeUtc), description: Schema.optionalKey(Schema.String), relationship: Schema.optionalKey(Relationship) };

const Source = Schema.Struct({ ...Described, bytes: Schema.Uint8Array, checksum: Schema.optionalKey(Schema.Boolean) });

const Portfolio = Schema.Struct({ view: Schema.Literals(Struct.keys(VIEWS)), initial: Schema.optionalKey(Schema.String) });

class Attachment extends Schema.Class<Attachment, { readonly brand: unique symbol }>('Attachment')({ ...Described, mime: Schema.Option(Described.mime), size: Schema.ByteSize }) {
    static readonly Source = Source;
    static readonly Portfolio = Portfolio;

    static readonly list = Effect.fn('Attachment.list')((document: PdfDocument) =>
        document.use('attachments', (pdf, _, own) =>
            Record.toEntries(pdf.getEmbeddedFiles()).flatMap(([name, specification]) =>
                ['UF', 'F']
                    .map((key) => specification.get('EF', key))
                    .filter((stream) => stream.isStream())
                    .slice(0, 1)
                    .map((stream) => {
                        const { mimetype, creationDate, modificationDate } = pdf.getFilespecParams(specification);
                        const size = stream.get('Params', 'Size');
                        return Attachment.make({
                            name,
                            mime: Option.fromNullOr(MIMEType.parse(mimetype)),
                            size: ByteSize.bytes(size.isNumber() ? size.asNumber() : own(stream.readStream()).getLength()),
                            ...(!stream.get('Params', 'CreationDate').isNull() && { created: DateTime.fromDateUnsafe(creationDate) }),
                            ...(!stream.get('Params', 'ModDate').isNull() && { modified: DateTime.fromDateUnsafe(modificationDate) }),
                            ...Option.match(PdfObject.text(specification.get('Desc')), { onNone: () => ({}), onSome: (description) => ({ description }) }),
                            ...Option.match(decodeRelationship(specification.get('AFRelationship').asName()), { onNone: () => ({}), onSome: (relationship) => ({ relationship }) }),
                        });
                    }),
            ),
        ),
    );

    static readonly read = Effect.fn('Attachment.read')((document: PdfDocument, name: string) =>
        document
            .use(`attachment ${name}`, (pdf, _, own) => Option.flatMapNullishOr(Record.get(pdf.getEmbeddedFiles(), name), (specification) => pdf.getEmbeddedFileContents(specification)).pipe(Option.map((contents) => own(contents).asUint8Array().slice())))
            .pipe(Effect.flatMap(Effect.fromOption(() => PdfError.of({ _tag: 'Missing' }, `attachment ${name}`)))),
    );

    static readonly add = Effect.fn('Attachment.add')((document: PdfDocument, { name, mime, bytes, created = UNDATED, modified = UNDATED, description, relationship, checksum }: typeof Source.Type) =>
        document.use(`attachment ${name}`, (pdf) => {
            withdraw(pdf, name);
            const specification = pdf.addEmbeddedFile(name, mime.essence, bytes, DateTime.toDateUtc(created), DateTime.toDateUtc(modified), checksum);
            Array.fromNullishOr(description).forEach((text) => {
                specification.put('Desc', pdf.newString(text));
            });
            Array.fromNullishOr(relationship).forEach((relation) => {
                specification.put('AFRelationship', relation);
                PdfObject.ensure(pdf.getTrailer().get('Root'), 'AF', () => pdf.newArray()).push(specification);
            });
            pdf.insertEmbeddedFile(name, specification);
        }),
    );

    static readonly remove = Effect.fn('Attachment.remove')((document: PdfDocument, name: string) =>
        document
            .use(`attachment ${name}`, (pdf) => {
                const [removed] = withdraw(pdf, name);
                Array.fromNullishOr(removed).forEach(() => pdf.deleteEmbeddedFile(name));
                return Option.fromUndefinedOr(removed);
            })
            .pipe(Effect.flatMap(Effect.fromOption(() => PdfError.of({ _tag: 'Missing' }, `attachment ${name}`))), Effect.asVoid),
    );

    static readonly portfolio = Effect.fn('Attachment.portfolio')((document: PdfDocument) =>
        document.use('portfolio', (pdf) =>
            Option.map(
                Option.liftPredicate(pdf.getTrailer().get('Root', 'Collection'), (collection) => collection.isDictionary()),
                (collection): typeof Portfolio.Type => ({ view: Struct.keys(VIEWS).find((view) => VIEWS[view] === collection.get('View').asName()) ?? 'Details', ...Option.match(PdfObject.text(collection.get('D')), { onNone: () => ({}), onSome: (initial) => ({ initial }) }) }),
            ),
        ),
    );

    static readonly setPortfolio = Effect.fn('Attachment.setPortfolio')((document: PdfDocument, portfolio: Option.Option<typeof Portfolio.Type>) =>
        document
            .use('portfolio', (pdf) => {
                const catalog = pdf.getTrailer().get('Root');
                return Option.match(portfolio, {
                    onNone: () => {
                        catalog.delete('Collection');
                        return Option.none<string>();
                    },
                    onSome: ({ view, initial }) => {
                        const absent = Option.filter(Option.fromUndefinedOr(initial), (name) => !Record.has(pdf.getEmbeddedFiles(), name));
                        PdfObject.put(catalog, Option.isNone(absent) ? { Collection: { Type: 'Collection', View: VIEWS[view], ...(initial !== undefined && { D: pdf.newString(initial) }) } } : {});
                        return absent;
                    },
                });
            })
            .pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (name) => Effect.fail(PdfError.of({ _tag: 'Missing' }, `attachment ${name}`)) }))),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const UNDATED = DateTime.subtract(DateTime.makeUnsafe(0), { seconds: 1 });

const decodeRelationship = Schema.decodeUnknownOption(Relationship);

const withdraw = (pdf: PDFDocument, name: string): readonly PDFObject[] => {
    const catalog = pdf.getTrailer().get('Root');
    const held = Option.toArray(Record.get(pdf.getEmbeddedFiles(), name));
    held.forEach((specification) => {
        const associated = PdfObject.elements(catalog.get('AF')).filter((file) => !PdfObject.isSame(file, specification));
        catalog.delete('AF');
        PdfObject.put(catalog, associated.length > 0 ? { AF: associated } : {});
        Option.toArray(PdfObject.present(catalog.get('Collection')))
            .filter((collection) => Option.contains(PdfObject.text(collection.get('D')), name))
            .forEach((collection) => {
                collection.delete('D');
            });
    });
    return held;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Attachment };
