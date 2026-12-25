import { Array, Effect, Option, Record, Schema, UndefinedOr } from 'effect';
import type { OutlineIterator, PDFDocument, PDFObject } from 'mupdf';
import type { PdfDocument } from '#/document';
import { Destination } from '#/interactive/destination';
import { PdfObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

const fields = { title: Schema.optionalKey(Schema.String), destination: Schema.optionalKey(Destination), open: Schema.Boolean };

type Encoded = Schema.Struct.Encoded<typeof fields> & { readonly children: readonly Encoded[] };

class OutlineItem extends Schema.Opaque<OutlineItem>()(Schema.Struct({ ...fields, children: Schema.Array(Schema.suspend((): Schema.Codec<OutlineItem, Encoded> => OutlineItem)) })) {
    static readonly read = Effect.fn('OutlineItem.read')((document: PdfDocument) => document.use('outline', (pdf) => readItems(pdf, pdf.loadOutline() ?? [])));

    static readonly write = Effect.fn('OutlineItem.write')(function* (document: PdfDocument, items: readonly OutlineItem[]) {
        yield* Destination.requirePages(document, destinations(items));
        yield* document.use('outline', (pdf, _, own) => {
            const iterator = own(pdf.outlineIterator());
            (pdf.loadOutline() ?? []).forEach(() => {
                iterator.delete();
            });
            insertItems(pdf, iterator, items);
            Option.toArray(PdfObject.present(pdf.getTrailer().get('Root', 'Outlines'))).forEach((outlines) => writeDestinations(outlines, items));
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const destinations = (items: readonly OutlineItem[]): readonly (typeof Destination.Type)[] => items.flatMap(({ destination, children }) => [...Array.fromNullishOr(destination), ...destinations(children)]);

const readItems = (pdf: PDFDocument, outline: NonNullable<ReturnType<PDFDocument['loadOutline']>>): readonly OutlineItem[] =>
    outline.map(({ title, uri, open, down = [] }) => OutlineItem.make({ ...(title !== undefined && { title }), ...Record.getSomes({ destination: Option.fromUndefinedOr(uri).pipe(Option.flatMap((address) => Destination.resolve(pdf, address))) }), open, children: readItems(pdf, down) }));

const insertItems = (pdf: PDFDocument, iterator: OutlineIterator, items: readonly OutlineItem[]): void =>
    items.forEach(({ title, destination, open, children }) => {
        const entry = { title, uri: UndefinedOr.map(destination, (target) => Destination.address(pdf, target)), open };
        iterator.insert(entry);
        iterator.prev();
        iterator.down();
        insertItems(pdf, iterator, children);
        iterator.up();
        iterator.update(entry);
        iterator.next();
    });

const writeDestinations = (owner: PDFObject, items: readonly OutlineItem[]): void =>
    Array.zip(
        Array.unfold(owner.get('First'), (entry) => Option.map(PdfObject.present(entry), (item) => [item, item.get('Next')])),
        items,
    ).forEach(([entry, { destination, children }]) => {
        Destination.writeFitB(entry, destination);
        writeDestinations(entry, children);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { OutlineItem };
