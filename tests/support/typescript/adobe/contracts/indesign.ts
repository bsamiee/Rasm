import { Schema } from 'effect';
import type { app, Justification, NothingEnum, SaveOptions, ScriptLanguage, UndoModes } from 'indesign-uxp-types/flat';
import { HostContract } from '#/host-contract';

// --- [FIXTURES] ------------------------------------------------------------------------

const inDesignContract = new HostContract({
    application: 'IDSN',
    module: 'indesign',
    state: Schema.Struct({ document: Schema.Int, page: Schema.Int }),
    open: (host: { readonly app: typeof app; readonly Justification: typeof Justification; readonly NothingEnum: typeof NothingEnum; readonly SaveOptions: typeof SaveOptions; readonly ScriptLanguage: typeof ScriptLanguage; readonly UndoModes: typeof UndoModes }) => {
        const document = host.app.documents.add(false);
        return { document: document.id, page: document.pages.item(0).id };
    },
    close: (host, { document }) => {
        host.app.documents.itemByID(document).close(host.SaveOptions.NO);
    },
    cases: [
        { name: 'compares enumerators by equals, and prints one as its member name', run: ({ Justification: { CENTER_ALIGN, LEFT_ALIGN } }) => [CENTER_ALIGN.equals(CENTER_ALIGN), CENTER_ALIGN.equals(LEFT_ALIGN), CENTER_ALIGN.toString()], expected: () => [true, false, 'CENTER_ALIGN'] },
        { name: 'answers a lookup of no object with one that reads as invalid', run: ({ app: { documents } }, { document }) => [document, 2_147_483_647].map((id) => documents.itemByID(id).isValid), expected: () => [true, false] },
        { name: 'lists the id of every document in one read', run: ({ app: { documents } }, { document }) => documents.everyItem().id.includes(document), expected: () => true },
        {
            name: 'addresses a page by its id under the document holding it, and names its class and that of its spread',
            run: ({ app: { documents } }, { document, page }) => {
                const pageObject = documents.itemByID(document).pages.itemByID(page);
                return [pageObject.constructorName, pageObject.parent.constructorName, pageObject.documentOffset, pageObject.toSpecifier().endsWith(`[@id=${page}]`)];
            },
            expected: () => ['Page', 'Spread', 0, true],
        },
        { name: 'resolves a specifier in ExtendScript to the object a plugin holds', run: (host, { document }) => host.app.documents.itemByID(document).equals(host.app.doScript('resolve(arguments[0])', host.ScriptLanguage.JAVASCRIPT, [`/document[@id=${document}]`])), expected: () => true },
        {
            name: 'finds a listener again by the name it was added under, until it is removed',
            run: ({ app: { documents } }, { document }) => {
                const { eventListeners } = documents.itemByID(document);
                eventListeners.add('afterSave', () => undefined, false, { name: 'contract:afterSave' });
                const validity = ['contract:afterSave', 'contract:afterOpen'].map((name) => eventListeners.itemByName(name).isValid);
                eventListeners.itemByName('contract:afterSave').remove();
                return [...validity, eventListeners.itemByName('contract:afterSave').isValid];
            },
            expected: () => [true, false, false],
        },
        {
            name: 'clears every find preference by one NOTHING',
            run: ({ app: host, NothingEnum: { NOTHING } }) => {
                Object.assign(host.findGrepPreferences, { findWhat: 'lot' });
                const pattern = host.findGrepPreferences.findWhat;
                Object.assign(host, { findGrepPreferences: NOTHING });
                return [pattern, host.findGrepPreferences.findWhat === 'lot'];
            },
            expected: () => ['lot', false],
        },
        {
            name: 'takes back what an undo step changed before its function threw',
            run: ({ app: host, ScriptLanguage: { UXPSCRIPT }, UndoModes: { ENTIRE_SCRIPT } }, { document }) => {
                const documentObject = host.documents.itemByID(document);
                Object.assign(documentObject, { label: 'before' });
                const step = () => {
                    Object.assign(documentObject, { label: 'during' });
                    throw new Error('stop');
                };
                try {
                    host.doScript(step, UXPSCRIPT, [], ENTIRE_SCRIPT, 'Contract');
                    return 'returned';
                } catch {
                    return documentObject.label;
                }
            },
            expected: () => 'before',
        },
        {
            name: 'finds and changes a match on a locked layer when told to',
            run: ({ app: host, NothingEnum: { NOTHING } }, { document, page }) => {
                const documentObject = host.documents.itemByID(document);
                const place = (contents: string) => {
                    const layer = documentObject.layers.add();
                    return { layer, frame: Object.assign(documentObject.pages.itemByID(page).textFrames.add(layer), { geometricBounds: [0, 0, 100, 100], contents }) };
                };
                const open = place('lot 1');
                const locked = place('lot 3');
                Object.assign(locked.layer, { locked: true });
                Object.assign(host, { findGrepPreferences: NOTHING, changeGrepPreferences: NOTHING, findChangeGrepOptions: NOTHING });
                Object.assign(host.findGrepPreferences, { findWhat: 'lot' });
                Object.assign(host.changeGrepPreferences, { changeTo: 'plot' });
                Object.assign(host.findChangeGrepOptions, { includeLockedLayersForFind: true });
                const matchCount = documentObject.findGrep().length;
                documentObject.changeGrep();
                Object.assign(host, { findGrepPreferences: NOTHING, changeGrepPreferences: NOTHING, findChangeGrepOptions: NOTHING });
                return [matchCount, open.frame.contents, locked.frame.contents];
            },
            expected: () => [2, 'plot 1', 'plot 3'],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inDesignContract };
