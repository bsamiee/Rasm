import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [TYPES] ---------------------------------------------------------------------------

interface Document {
    readonly fullName: { readonly toString: () => string };
    readonly artboards: ArrayLike<{ readonly artboardRect: readonly number[] }>;
    readonly pathItems: { readonly rectangle: (top: number, left: number, width: number, height: number) => { readonly uuid: string } };
    readonly close: (saving: unknown) => void;
}
declare const resolve: (specifier: string) => { readonly uuid: string; readonly parentDocument: Document; readonly visibleBounds: readonly number[] };
declare const SaveOptions: { readonly DONOTSAVECHANGES: unknown };

// --- [FIXTURES] ------------------------------------------------------------------------

const illustratorContract = new HostContract({
    application: 'ILST',
    module: 'illustrator',
    state: Schema.Struct({ document: Schema.String, item: Schema.String }),
    open: ({ app }: { readonly app: { readonly documents: ArrayLike<Document> & { readonly add: () => Document }; readonly getSelectedToolName: () => string; readonly selectTool: (name: string) => void } }) => {
        const document = app.documents.add();
        const item = document.pathItems.rectangle(40, 10, 30, 20);
        return { document: document.fullName.toString(), item: item.uuid };
    },
    close: ({ app }, { document }) => {
        Array.from(app.documents)
            .filter(({ fullName }) => fullName.toString() === document)
            .forEach((held) => {
                held.close(SaveOptions.DONOTSAVECHANGES);
            });
    },
    cases: [
        { name: 'resolves a page item by its UUID in the document its full name names', run: (_, { document, item }) => resolve(`/document[@fullName="${document}"]/pageItem[@uuid="${item}"]`).uuid, expected: ({ item }) => item },
        { name: 'answers a page item with the document holding it', run: (_, { document, item }) => resolve(`/document[@fullName="${document}"]/pageItem[@uuid="${item}"]`).parentDocument.fullName.toString(), expected: ({ document }) => document },
        {
            name: 'bounds an artboard and a page item by left, top, right and bottom, top above bottom',
            run: ({ app }, { document, item }) =>
                Array.from(app.documents)
                    .filter(({ fullName }) => fullName.toString() === document)
                    .flatMap(({ artboards }) => [artboards[0]?.artboardRect ?? [], resolve(`/document[@fullName="${document}"]/pageItem[@uuid="${item}"]`).visibleBounds])
                    .map(([left = 0, top = 0, right = 0, bottom = 0, ...rest]) => left < right && bottom < top && rest.length === 0),
            expected: () => [true, true],
        },
        {
            name: 'answers the name of a tool it selected',
            run: ({ app }) => {
                const before = app.getSelectedToolName();
                app.selectTool('Adobe Direct Select Tool');
                const selected = app.getSelectedToolName();
                app.selectTool(before);
                return selected;
            },
            expected: () => 'Adobe Direct Select Tool',
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { illustratorContract };
