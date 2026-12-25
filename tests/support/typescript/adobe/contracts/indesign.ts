import { Schema } from 'effect';
import type { app, Justification, SaveOptions, ScriptLanguage } from 'indesign-uxp-types/flat';
import { HostContract } from '#/host-contract';

// --- [FIXTURES] ------------------------------------------------------------------------

const inDesign = new HostContract({
    application: 'IDSN',
    module: 'indesign',
    state: Schema.Struct({ document: Schema.Int, page: Schema.Int }),
    open: (host: { readonly app: typeof app; readonly Justification: typeof Justification; readonly SaveOptions: typeof SaveOptions; readonly ScriptLanguage: typeof ScriptLanguage }) => {
        const document = host.app.documents.add(false);
        return { document: document.id, page: document.pages.item(0).id };
    },
    close: (host, { document }) => {
        host.app.documents.itemByID(document).close(host.SaveOptions.NO);
    },
    cases: [
        {
            name: 'compares enumerators by equals, and prints one as its member name',
            run: ({ Justification: { CENTER_ALIGN, LEFT_ALIGN } }) => [CENTER_ALIGN.equals(CENTER_ALIGN), CENTER_ALIGN.equals(LEFT_ALIGN), CENTER_ALIGN.toString()],
            expected: () => [true, false, 'CENTER_ALIGN'],
        },
        { name: 'answers a lookup of no object with one that reads as invalid', run: ({ app: { documents } }, { document }) => [document, 2_147_483_647].map((id) => documents.itemByID(id).isValid), expected: () => [true, false] },
        { name: 'lists the id of every document in one read', run: ({ app: { documents } }, { document }) => documents.everyItem().id.includes(document), expected: () => true },
        {
            name: 'addresses a page by its id under the document holding it, and names its class and that of its spread',
            run: ({ app: { documents } }, { document, page }) => {
                const held = documents.itemByID(document).pages.itemByID(page);
                return [held.constructorName, held.parent.constructorName, held.documentOffset, held.toSpecifier().endsWith(`[@id=${page}]`)];
            },
            expected: () => ['Page', 'Spread', 0, true],
        },
        { name: 'resolves a specifier in ExtendScript to the object a plugin holds', run: (host, { document }) => host.app.documents.itemByID(document).equals(host.app.doScript('resolve(arguments[0])', host.ScriptLanguage.JAVASCRIPT, [`/document[@id=${document}]`])), expected: () => true },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inDesign };
