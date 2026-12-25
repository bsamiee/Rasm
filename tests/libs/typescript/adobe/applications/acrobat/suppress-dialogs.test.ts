import { fileURLToPath } from 'node:url';
import { assert, layer } from '@effect/vitest';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Cause, Context, Effect, Function, Layer, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const REACHED = 'reached Acrobat';

// --- [FIXTURES] ------------------------------------------------------------------------

class Acrobat extends Context.Service<Acrobat>()('@rasm/test-acrobat/suppress-dialogs.test/Acrobat', {
    make: Effect.map(
        bundleScript([fileURLToPath(import.meta.resolve('@rasm/acrobat/suppress-dialogs.es5'))], 'dialogs'),
        (dialogs) => (script: string) =>
            Effect.try({
                try: () => {
                    const called = (methods: readonly string[]) => Record.fromIterableWith(methods, (method) => [method, () => REACHED]);
                    class Report {
                        readonly title: string;
                        constructor(title: string) {
                            this.title = title;
                        }
                    }
                    const doc = {
                        ...called(['addAnnot', 'addEmbeddedFile', 'applyRedactions', 'buttonImportIcon', 'checkText', 'closeDoc', 'exportDataObject', 'importDataObject', 'importIcon', 'importTextData', 'print', 'saveAs', 'signatureSign', 'submitForm']),
                        dirty: false,
                        parent: null,
                        pages: (): readonly unknown[] => [doc],
                        isReceiver(this: unknown) {
                            return this === doc;
                        },
                        isOwnParent: () => Object.is(doc.parent, doc),
                        receives: (left: unknown, right: unknown) => left === 'left' && right === 42,
                        receivesCycle: (node: { readonly self: unknown; readonly target: unknown }) => node.self === node && node.target === doc,
                        receivesReport: (report: unknown) => report instanceof Report && report.title === 'Q4',
                        visit: (callback: (this: unknown, page: unknown) => unknown) => callback.call(doc, doc) === doc,
                    };
                    const draft = { ...called(['closeDoc']), dirty: true, path: '/draft.pdf' };
                    const app = called(['alert', 'browseForDoc', 'execDialog', 'execMenuItem', 'mailMsg', 'popUpMenu', 'response']);
                    return runEcmaScript(`${dialogs}\n(function (root) { return (function (app, doc, draft, Report) { return ${script}; })(root.app, root.doc, root.draft, root.Report); })(dialogs.suppressDialogs(function () { return this; }()).root);`, 5, { app, doc, draft, Report });
                },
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
        { script: 'doc.importTextData()', cancelled: -1 },
        { script: 'doc.importTextData("/rows.tsv")', cancelled: -2 },
        { script: 'doc.importTextData({ cPath: "/rows.tsv" })', cancelled: -2 },
        { script: 'doc.importIcon("Stamp")', cancelled: 1 },
        { script: 'doc.buttonImportIcon()', cancelled: 1 },
        { script: 'doc.exportDataObject({ cName: "sheet" })', cancelled: undefined },
        { script: 'doc.print(true)', cancelled: undefined },
        { script: 'doc.print({ interactive: 1, constants: { interactionLevel: { automatic: 0, full: 1, silent: 2 } } })', cancelled: undefined },
        { script: 'doc.signatureSign({ bUI: true })', cancelled: false },
        { script: 'doc.signatureSign({ nUI: 1 })', cancelled: false },
        { script: 'doc.applyRedactions({ bShowConfirmation: true })', cancelled: false },
    ])('answers $script as its cancelled dialog does', ({ script, cancelled }) =>
        Acrobat.pipe(
            Effect.flatMap(Function.apply(script)),
            Effect.map((answer) => assert.strictEqual(answer, cancelled)),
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
        'draft.closeDoc()',
        'draft.closeDoc({ bNoSave: false })',
        'doc.saveAs("/a.pdf", "com.adobe.acrobat.docx", "", false, true)',
        'doc.saveAs({ cPath: "/a.pdf", bPromptToOverwrite: true })',
        'doc.submitForm({ cURL: "https://a.test", cPassword: true })',
        'doc.importDataObject("sheet")',
        'doc.addEmbeddedFile()',
        'doc.addEmbeddedFile({})',
        'doc.exportDataObject("sheet", "/sheet.csv", true)',
        'doc.addAnnot({ type: "FileAttachment" })',
        'doc.checkText("ink")',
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
        'app.mailMsg(false, "a@b.test")',
        'app.mailMsg({ bUI: false, cTo: "a@b.test" })',
        'doc.closeDoc()',
        'draft.closeDoc(true)',
        'draft.closeDoc({ bNoSave: true })',
        'doc.saveAs("/a.pdf")',
        'doc.saveAs({ cPath: "/a.pdf", bPromptToOverwrite: false })',
        'doc.submitForm("https://a.test")',
        'doc.importTextData("/rows.tsv", 0)',
        'doc.importDataObject("sheet", "/sheet.csv")',
        'doc.addEmbeddedFile({ cDIPath: "/sheet.csv" })',
        'doc.exportDataObject({ cName: "sheet", cDIPath: "/sheet.csv", bAllowAuth: false })',
        'doc.addAnnot({ type: "FileAttachment", cAttachmentPath: "/sheet.csv" })',
        'doc.addAnnot({ type: "Text" })',
        'doc.buttonImportIcon("/icon.pdf")',
        'doc.buttonImportIcon({ nPage: 0 })',
        'doc.print(false)',
        'doc.print({ interactive: 2, constants: { interactionLevel: { automatic: 0, full: 1, silent: 2 } } })',
        'doc.print({ printParams: { interactive: 2, constants: { interactionLevel: { automatic: 0, full: 1, silent: 2 } } } })',
        'doc.signatureSign({ bUI: false, nUI: 0 })',
    ])('passes %s, which opens no dialog, to Acrobat', (script) =>
        Acrobat.pipe(
            Effect.flatMap(Function.apply(script)),
            Effect.map((answer) => assert.strictEqual(answer, REACHED)),
        ),
    );

    it.effect.each([
        { kept: 'one identity per object', script: 'doc.pages()[0] === doc' },
        { kept: 'the receiver of a native method', script: 'doc.isReceiver()' },
        { kept: 'the order of arguments', script: 'doc.receives("left", 42)' },
        { kept: 'the native object behind an assigned one', script: '(doc.parent = doc, doc.isOwnParent())' },
        { kept: 'a cycle inside an argument', script: '(function (node) { node.self = node; return doc.receivesCycle(node); })({ target: doc })' },
        { kept: 'the receiver, argument and result of a callback', script: 'doc.visit(function (page) { return this === doc && page === doc ? page : null; })' },
        { kept: 'the class of a constructed object', script: 'doc.receivesReport(new Report("Q4"))' },
    ])('keeps $kept between script and Acrobat', ({ script }) =>
        Acrobat.pipe(
            Effect.flatMap(Function.apply(script)),
            Effect.map((answer) => assert.isTrue(answer)),
        ),
    );
});
