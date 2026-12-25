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
                const held = documents.itemByID(document).pages.itemByID(page);
                return [held.constructorName, held.parent.constructorName, held.documentOffset, held.toSpecifier().endsWith(`[@id=${page}]`)];
            },
            expected: () => ['Page', 'Spread', 0, true],
        },
        { name: 'resolves a specifier in ExtendScript to the object a plugin holds', run: (host, { document }) => host.app.documents.itemByID(document).equals(host.app.doScript('resolve(arguments[0])', host.ScriptLanguage.JAVASCRIPT, [`/document[@id=${document}]`])), expected: () => true },
        {
            name: 'finds a listener again by the name it was added under, until it is removed',
            run: ({ app: { documents } }, { document }) => {
                const { eventListeners } = documents.itemByID(document);
                eventListeners.add('afterSave', () => undefined, false, { name: 'contract:afterSave' });
                const found = ['contract:afterSave', 'contract:afterOpen'].map((name) => eventListeners.itemByName(name).isValid);
                eventListeners.itemByName('contract:afterSave').remove();
                return [...found, eventListeners.itemByName('contract:afterSave').isValid];
            },
            expected: () => [true, false, false],
        },
        {
            name: 'clears every find preference by one NOTHING',
            run: ({ app: host, NothingEnum: { NOTHING } }) => {
                Object.assign(host.findGrepPreferences, { findWhat: 'lot' });
                const held = host.findGrepPreferences.findWhat;
                Object.assign(host, { findGrepPreferences: NOTHING });
                return [held, host.findGrepPreferences.findWhat === 'lot'];
            },
            expected: () => ['lot', false],
        },
        {
            name: 'takes back what an undo step changed before its function threw',
            run: ({ app: host, ScriptLanguage: { UXPSCRIPT }, UndoModes: { ENTIRE_SCRIPT } }, { document }) => {
                const held = host.documents.itemByID(document);
                Object.assign(held, { label: 'before' });
                const step = () => {
                    Object.assign(held, { label: 'during' });
                    throw new Error('stop');
                };
                try {
                    host.doScript(step, UXPSCRIPT, [], ENTIRE_SCRIPT, 'Contract');
                    return 'returned';
                } catch {
                    return held.label;
                }
            },
            expected: () => 'before',
        },
        {
            name: 'finds a match on a locked layer when told to, and leaves it out of the change',
            run: ({ app: host, NothingEnum: { NOTHING } }, { document, page }) => {
                const held = host.documents.itemByID(document);
                const place = (contents: string) => {
                    const layer = held.layers.add();
                    return { layer, frame: Object.assign(held.pages.itemByID(page).textFrames.add(layer), { contents }) };
                };
                const open = place('lot 1');
                const locked = place('lot 3');
                Object.assign(locked.layer, { locked: true });
                Object.assign(host, { findGrepPreferences: NOTHING, changeGrepPreferences: NOTHING, findChangeGrepOptions: NOTHING });
                Object.assign(host.findGrepPreferences, { findWhat: 'lot' });
                Object.assign(host.changeGrepPreferences, { changeTo: 'plot' });
                Object.assign(host.findChangeGrepOptions, { includeLockedLayersForFind: true });
                const found = held.findGrep().length;
                held.changeGrep();
                Object.assign(host, { findGrepPreferences: NOTHING, changeGrepPreferences: NOTHING, findChangeGrepOptions: NOTHING });
                return [found, open.frame.contents, locked.frame.contents];
            },
            expected: () => [2, 'plot 1', 'lot 3'],
        },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { inDesignContract };
