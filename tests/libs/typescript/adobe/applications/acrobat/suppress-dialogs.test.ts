import { fileURLToPath } from 'node:url';
import { assert, layer } from '@effect/vitest';
import { suppressDialogs } from '@rasm/acrobat/suppress-dialogs.es5';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Cause, Context, Effect, Function, Layer, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REACHED = 'reached Acrobat';
const { names } = suppressDialogs({});

// --- [FIXTURES] ------------------------------------------------------------------------

const fakeMethods = (methods: readonly string[]) => Record.fromIterableWith(methods, (method) => [method, () => REACHED]);
const makeHost = () => {
    class Report {
        readonly title: string;
        constructor(title: string) {
            this.title = title;
        }
    }
    class Field {
        readonly #name: string;
        constructor(name: string) {
            this.#name = name;
        }
        get name() {
            return this.#name;
        }
        buttonImportIcon() {
            return `${this.#name} ${REACHED}`;
        }
        isReceiver(name: string) {
            return this.#name === name;
        }
    }
    const fields = Record.fromIterableWith(['Lot', 'Site'], (name) => [name, new Field(name)]);
    const doc = {
        ...fakeMethods([
            'addAnnot',
            'addEmbeddedFile',
            'applyRedactions',
            'buttonImportIcon',
            'checkText',
            'closeDoc',
            'encryptUsingPolicy',
            'exportDataObject',
            'importDataObject',
            'importIcon',
            'importTextData',
            'print',
            'saveAs',
            'signatureSign',
            'submitForm',
        ]),
        dirty: false,
        info: { Title: 'Lots' },
        parent: null,
        record: { cName: 'File', oChildren: [] },
        fills: (record: object) => {
            Object.assign(record, { status: 200 });
        },
        getDataObject: (name: string) => ({ path: name === 'offer' ? 'Offer.PDF' : 'sheet.csv' }),
        getField: (name: 'Lot' | 'Site') => fields[name],
        isOwnParent: () => Object.is(doc.parent, doc),
        isReceiver(this: unknown) {
            return this === doc;
        },
        pages: (): readonly unknown[] => [doc],
        readInformation: () => ({ ...doc.info }),
        receives: (left: unknown, right: unknown) => left === 'left' && right === 42,
        receivesCycle: (node: { readonly self: unknown; readonly target: unknown }) => node.self === node && node.target === doc,
        receivesReport: (report: unknown) => report instanceof Report && report.title === 'Q4',
        visit: (callback: (this: unknown, page: unknown) => unknown) => callback.call(doc, doc) === doc,
    };
    const unsaved = { ...fakeMethods(['closeDoc']), path: '/draft.pdf' };
    return {
        ...doc,
        app: { ...fakeMethods(['alert', 'browseForDoc', 'execDialog', 'execMenuItem', 'mailMsg', 'popUpMenu', 'response']), media: fakeMethods(['alertFileNotFound']) },
        doc,
        draft: { ...unsaved, dirty: true },
        fresh: { ...unsaved, dirty: false, requiresFullSave: true },
        security: fakeMethods(['chooseSecurityPolicy', 'getSecurityPolicies']),
        SOAP: fakeMethods(['request']),
        interactionLevel: { automatic: 0, full: 1, silent: 2 },
        Report,
    };
};

class Acrobat extends Context.Service<Acrobat>()('@rasm/test-acrobat/suppress-dialogs.test/Acrobat', {
    make: Effect.map(
        bundleScript([fileURLToPath(import.meta.resolve('@rasm/acrobat/suppress-dialogs.es5'))], 'suppression'),
        (library) => (script: string) =>
            Effect.try({
                try: () =>
                    runEcmaScript(
                        `var defined = 0, defineProperty = Object.defineProperty; Object.defineProperty = function (target, name, descriptor) { defined += 1; return defineProperty(target, name, descriptor); };\n${library}\n(function (self) { return suppression.suppressDialogs(self).run(function (${names.join(', ')}) { return function () { var doc = this.doc, draft = this.draft, fresh = this.fresh, constants = { interactionLevel: this.interactionLevel }; return ${script}; }; }, self); })(this);`,
                        5,
                        makeHost(),
                    ),
                catch: (cause) => new Cause.UnknownError(cause, 'script threw'),
            }),
    ),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Acrobat, Acrobat.make))('suppressDialogs', (it) => {
    it.effect.each([
        { script: 'app.alert("Saved")', cancelled: 1 },
        { script: 'app.alert("Saved", 0, 0)', cancelled: 1 },
        { script: 'app.alert("Save?", 0, 1)', cancelled: 2 },
        { script: 'app.alert("Save?", 0, 2)', cancelled: 3 },
        { script: 'app.alert("Save?", 0, 3)', cancelled: 2 },
        { script: 'app.alert({ cMsg: "Save?", nType: 2 })', cancelled: 3 },
        { script: 'app.response("Name?")', cancelled: null },
        { script: 'app.popUpMenu("Ink", "Paper")', cancelled: null },
        { script: 'app.execDialog({})', cancelled: 'cancel' },
        { script: 'app.browseForDoc()', cancelled: undefined },
        { script: 'app.mailMsg()', cancelled: undefined },
        { script: 'app.mailMsg(true, "a@b.test")', cancelled: undefined },
        { script: 'app.mailMsg({ bUI: true, cTo: "a@b.test" })', cancelled: undefined },
        { script: 'app.media.alertFileNotFound(doc, "lots.mov")', cancelled: false },
        { script: 'security.chooseSecurityPolicy()', cancelled: null },
        { script: 'doc.importTextData()', cancelled: -1 },
        { script: 'doc.importTextData("/rows.tsv")', cancelled: -2 },
        { script: 'doc.importTextData({ cPath: "/rows.tsv" })', cancelled: -2 },
        { script: 'doc.importIcon("Stamp")', cancelled: 1 },
        { script: 'doc.importIcon("Stamp", null)', cancelled: 1 },
        { script: 'doc.buttonImportIcon()', cancelled: 1 },
        { script: 'doc.exportDataObject({ cName: "sheet" })', cancelled: undefined },
        { script: 'doc.exportDataObject({ cName: "offer", nLaunch: 1 })', cancelled: undefined },
        { script: 'doc.print(true)', cancelled: undefined },
        { script: 'doc.print({ interactive: 1, constants: constants })', cancelled: undefined },
        { script: 'doc.print(false, 0, 0, true, false, false, false, true, { interactive: 1, constants: constants })', cancelled: undefined },
        { script: 'doc.encryptUsingPolicy({ oPolicy: {}, bUI: true })', cancelled: { errorCode: 2 } },
        { script: 'doc.signatureSign({ bUI: true })', cancelled: false },
        { script: 'doc.signatureSign({ nUI: 1 })', cancelled: false },
        { script: 'doc.applyRedactions({ bShowConfirmation: true })', cancelled: false },
        { script: 'print()', cancelled: undefined },
        { script: 'getField("Lot").buttonImportIcon()', cancelled: 1 },
    ])('answers $script as its cancelled dialog does', ({ script, cancelled }) =>
        Acrobat.pipe(
            Effect.flatMap(Function.apply(script)),
            Effect.map((answer) => assert.deepEqual(answer, cancelled)),
        ),
    );

    it.effect.each([true, false])(
        'leaves the checkbox of an alert at its initial value %s',
        Effect.fnUntraced(function* (initial) {
            const evaluate = yield* Acrobat;
            assert.strictEqual(yield* evaluate(`(function (checkbox) { app.alert({ cMsg: "Save?", oCheckbox: checkbox }); return checkbox.bAfterValue; })({ cMsg: "Always", bInitialValue: ${initial} })`), initial);
        }),
    );

    it.effect.each([
        'app.execMenuItem("SaveAs")',
        'app.execMenuItem({ cMenuItem: "Open" })',
        'app.execMenuItem("Print")',
        'app.execMenuItem("Close", draft)',
        'draft.closeDoc()',
        'draft.closeDoc({ bNoSave: false })',
        'fresh.closeDoc()',
        'doc.saveAs("/a.pdf", "com.adobe.acrobat.docx", "", false, true)',
        'doc.saveAs({ cPath: "/a.pdf", bPromptToOverwrite: true })',
        'doc.submitForm({ cURL: "https://a.test", cPassword: true })',
        'doc.importDataObject("sheet")',
        'importDataObject("sheet")',
        'doc.addEmbeddedFile()',
        'doc.addEmbeddedFile({})',
        'doc.exportDataObject("sheet", "/sheet.csv", true)',
        'doc.exportDataObject("sheet", "/sheet.csv", false, 1)',
        'doc.addAnnot({ type: "FileAttachment" })',
        'doc.checkText("ink")',
        'security.getSecurityPolicies(true)',
        'SOAP.request({ cURL: "https://a.test", oRequest: {} })',
        'SOAP.request({ cURL: "https://a.test", oAuthenticate: { UsePlatformAuth: true } })',
    ])(
        'refuses %s, whose dialog has no cancelled answer',
        Effect.fnUntraced(function* (script) {
            const evaluate = yield* Acrobat;
            assert.deepInclude((yield* evaluate(script).pipe(Effect.asVoid, Effect.flip)).cause, { _tag: 'IllegalArgument' });
        }),
    );

    it.effect.each([
        'app.execMenuItem("Copy")',
        'app.execMenuItem("toString")',
        'app.execMenuItem("Close")',
        'app.mailMsg(false, "a@b.test")',
        'app.mailMsg({ bUI: false, cTo: "a@b.test" })',
        'doc.closeDoc()',
        'draft.closeDoc(true)',
        'draft.closeDoc({ bNoSave: true })',
        'doc.saveAs("/a.pdf")',
        'doc.saveAs({ cPath: "/a.pdf", bPromptToOverwrite: false })',
        'doc.submitForm({ cURL: "https://a.test", cPassword: "secret" })',
        'doc.importTextData("/rows.tsv", 0)',
        'doc.importDataObject("sheet", "/sheet.csv")',
        'doc.addEmbeddedFile({ cDIPath: "/sheet.csv" })',
        'doc.exportDataObject({ cName: "sheet", cDIPath: "/sheet.csv", bAllowAuth: false })',
        'doc.exportDataObject({ cName: "offer", nLaunch: 2 })',
        'doc.addAnnot({ type: "FileAttachment", cAttachmentPath: "/sheet.csv" })',
        'doc.addAnnot({ type: "Text" })',
        'doc.buttonImportIcon("/icon.pdf")',
        'doc.buttonImportIcon({ nPage: 0 })',
        'doc.print(false)',
        'doc.print({ interactive: 2, constants: constants })',
        'doc.print({ interactive: 1, constants: constants, fileName: "/lots.ps" })',
        'doc.print({ printParams: { interactive: 2, constants: constants } })',
        'doc.signatureSign({ bUI: false, nUI: 0 })',
        'security.getSecurityPolicies()',
        'SOAP.request({ cURL: "https://a.test", oAuthenticate: { Username: "lot", Password: "7" } })',
        'closeDoc()',
    ])('passes %s, which opens no dialog, to Acrobat', (script) =>
        Acrobat.pipe(
            Effect.flatMap(Function.apply(script)),
            Effect.map((answer) => assert.strictEqual(answer, REACHED)),
        ),
    );

    it.effect.each([
        { preserved: 'one identity per object', script: 'doc.pages()[0] === doc && getField("Lot") === doc.getField("Lot")' },
        { preserved: 'the receiver of a method', script: 'doc.isReceiver() && getField("Site").isReceiver("Site")' },
        { preserved: 'the order of arguments', script: 'doc.receives("left", 42)' },
        { preserved: 'the Acrobat object behind an assigned one', script: '(doc.parent = doc, doc.isOwnParent())' },
        { preserved: 'a cycle inside an argument', script: '(function (node) { node.self = node; return doc.receivesCycle(node); })({ target: doc })' },
        { preserved: 'the receiver, argument and result of a callback', script: 'doc.visit(function (page) { return this === doc && page === doc ? page : null; })' },
        { preserved: 'the class of a constructed object', script: 'doc.receivesReport(new Report("Q4"))' },
        { preserved: 'what Acrobat writes into an argument', script: '(function (record) { doc.fills(record); return record.status === 200; })({})' },
        { preserved: 'a field added to the information of a document', script: '(doc.info.ISBN = "1-56592-234-4", doc.readInformation().ISBN === "1-56592-234-4")' },
        { preserved: 'the keys of a record', script: 'Object.keys(doc.record).join() === "cName,oChildren"' },
    ])('keeps $preserved between script and Acrobat', ({ script }) =>
        Acrobat.pipe(
            Effect.flatMap(Function.apply(script)),
            Effect.map((answer) => assert.isTrue(answer)),
        ),
    );

    it.effect(
        'defines the members of a class once, however many of its objects a script reads',
        Effect.fnUntraced(function* () {
            const evaluate = yield* Acrobat;
            assert.strictEqual(yield* evaluate('(function (start) { var lot = getField("Lot").name, first = defined; var site = getField("Site").name; return lot + (defined - first < first - start) + site; })(defined)'), 'LottrueSite');
        }),
    );
});
