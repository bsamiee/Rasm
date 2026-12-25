import { HostCases } from '@rasm/testing/adobe/host-cases';
import type indesign from 'adobe:indesign';
import { Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const conformance = new HostCases({
    application: 'IDSN',
    module: 'indesign',
    state: Schema.Struct({ document: Schema.Int, page: Schema.Int }),
    open: ({ app }: typeof indesign) => {
        const document = app.documents.add(false);
        return { document: document.id, page: document.pages.item(0).id };
    },
    close: ({ app, SaveOptions }, { document }) => {
        app.documents.itemByID(document).close(SaveOptions.NO);
    },
    cases: [
        {
            name: 'compares enumerators by equals, and prints one as its member name',
            run: ({ Justification }) => [Justification.CENTER_ALIGN.equals(Justification.CENTER_ALIGN), Justification.CENTER_ALIGN.equals(Justification.LEFT_ALIGN), Justification.CENTER_ALIGN.toString()],
            expected: () => [true, false, 'CENTER_ALIGN'],
        },
        { name: 'answers a lookup of no object with one that reads as invalid', run: ({ app }, { document }) => [document, 2_147_483_647].map((id) => app.documents.itemByID(id).isValid), expected: () => [true, false] },
        { name: 'lists the id of every document in one read', run: ({ app }, { document }) => app.documents.everyItem().id.includes(document), expected: () => true },
        {
            name: 'addresses a page by its id under the document holding it, and names its class and that of its spread',
            run: ({ app }, { document, page }) => {
                const held = app.documents.itemByID(document).pages.itemByID(page);
                return [held.constructorName, held.parent.constructorName, held.documentOffset, held.toSpecifier().endsWith(`[@id=${page}]`)];
            },
            expected: () => ['Page', 'Spread', 0, true],
        },
        { name: 'resolves a specifier in ExtendScript to the object a plugin holds', run: ({ app, ScriptLanguage }, { document }) => app.documents.itemByID(document).equals(app.doScript('resolve(arguments[0])', ScriptLanguage.JAVASCRIPT, [`/document[@id=${document}]`])), expected: () => true },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { conformance };
