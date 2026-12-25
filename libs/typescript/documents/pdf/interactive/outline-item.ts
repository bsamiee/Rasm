import { Array, Effect, Option, Record, Schema, UndefinedOr } from 'effect';
import type { OutlineIterator, PDFDocument, PDFObject } from 'mupdf';
import type { PdfDocument } from '#/document';
import { PdfObject } from '#/engines/object';
import { Destination } from '#/interactive/destination';

// --- [TYPES] ---------------------------------------------------------------------------

const fields = { title: Schema.optionalKey(Schema.String), destination: Schema.optionalKey(Destination), open: Schema.Boolean };

type Encoded = Schema.Struct.Encoded<typeof fields> & { readonly children: readonly Encoded[] };

class OutlineItem extends Schema.Opaque<OutlineItem>()(Schema.Struct({ ...fields, children: Schema.Array(Schema.suspend((): Schema.Codec<OutlineItem, Encoded> => OutlineItem)) })) {
    static readonly read = Effect.fn('OutlineItem.read')((document: PdfDocument) => document.use('outline', (pdf) => outlined(pdf, pdf.loadOutline() ?? [])));

    static readonly write = Effect.fn('OutlineItem.write')(function* (document: PdfDocument, items: readonly OutlineItem[]) {
        yield* Destination.reach(document, destinations(items));
        yield* document.use('outline', (pdf, _, own) => {
            const iterator = own(pdf.outlineIterator());
            (pdf.loadOutline() ?? []).forEach(() => {
                iterator.delete();
            });
            insert(pdf, iterator, items);
            Option.toArray(PdfObject.present(pdf.getTrailer().get('Root', 'Outlines'))).forEach((outlines) => settle(outlines, items));
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const destinations = (items: readonly OutlineItem[]): readonly (typeof Destination.Type)[] => items.flatMap(({ destination, children }) => [...Array.fromNullishOr(destination), ...destinations(children)]);

const outlined = (pdf: PDFDocument, outline: NonNullable<ReturnType<PDFDocument['loadOutline']>>): readonly OutlineItem[] =>
    outline.map(({ title, uri, open, down = [] }) => OutlineItem.make({ ...(title !== undefined && { title }), ...Record.getSomes({ destination: Option.fromUndefinedOr(uri).pipe(Option.flatMap((address) => Destination.resolve(pdf, address))) }), open, children: outlined(pdf, down) }));

const insert = (pdf: PDFDocument, iterator: OutlineIterator, items: readonly OutlineItem[]): void =>
    items.forEach(({ title, destination, open, children }) => {
        const entry = { title, uri: UndefinedOr.map(destination, (placed) => Destination.address(pdf, placed)), open };
        iterator.insert(entry);
        iterator.prev();
        iterator.down();
        insert(pdf, iterator, children);
        iterator.up();
        iterator.update(entry);
        iterator.next();
    });

const settle = (owner: PDFObject, items: readonly OutlineItem[]): void =>
    Array.zip(
        Array.unfold(owner.get('First'), (entry) => Option.map(PdfObject.present(entry), (held) => [held, held.get('Next')])),
        items,
    ).forEach(([entry, { destination, children }]) => {
        Destination.settle(entry, destination);
        settle(entry, children);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { OutlineItem };
