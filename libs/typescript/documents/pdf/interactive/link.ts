import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option, Schema } from 'effect';
import type { PDFDocument, PDFPage } from 'mupdf';
import { PdfObject } from '#/engines/object';
import { Destination } from '#/interactive/destination';
import type { Page } from '#/page';

// --- [VALUES] --------------------------------------------------------------------------

const REMOVED = 'about:removed';

// --- [TYPES] ---------------------------------------------------------------------------

class Link extends Schema.Class<Link, { readonly brand: unique symbol }>('Link')({ bounds: Box, destination: Schema.Option(Destination) }) {
    static readonly list = Effect.fn('Link.list')((page: Page) => page.use((loaded, pdf, _, own) => loaded.getLinks().map((handle) => described(pdf, own(handle)))));

    static readonly add = Effect.fn('Link.add')(function* (page: Page, { bounds, destination }: { readonly bounds: Box; readonly destination: typeof Destination.Type }) {
        yield* Destination.reach(page.document, [destination]);
        yield* page.use((loaded, pdf, _, own) => {
            own(loaded.createLink(bounds.toTuple(), Destination.address(pdf, destination)));
            const annotations = loaded.getObject().get('Annots');
            Destination.settle(annotations.get(annotations.length - 1), destination);
        });
    });

    static readonly remove = Effect.fn('Link.remove')((page: Page, predicate: (link: Link) => boolean) =>
        page.use((loaded, pdf, _, own) => {
            const matching = loaded.getLinks().filter((handle) => predicate(described(pdf, own(handle))));
            const annotations = loaded.getObject().get('Annots');
            matching.forEach((handle) => {
                handle.setURI(REMOVED);
                loaded.deleteLink(handle);
            });
            PdfObject.put(loaded.getObject(), { Annots: PdfObject.elements(annotations).filter((annotation) => !Option.contains(PdfObject.text(annotation.get('A', 'URI')), REMOVED)) });
            return matching.length;
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const described = (pdf: PDFDocument, handle: ReturnType<PDFPage['getLinks']>[number]): Link => Link.make({ bounds: Box.fromTuple(handle.getBounds()), destination: Destination.resolve(pdf, handle.getURI()) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Link };
