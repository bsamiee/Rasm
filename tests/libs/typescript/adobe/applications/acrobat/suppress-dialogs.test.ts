import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { AcrobatEnvelope } from '@rasm/acrobat/envelope';
import { suppressDialogs } from '@rasm/acrobat/suppress-dialogs.es5';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Array, Cause, Effect, Predicate, Record, Result, Schema } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALWAYS_APP_CASES = [
    { method: 'response', expected: null },
    { method: 'browseForDoc', expected: undefined },
    { method: 'popUpMenu', expected: null },
    { method: 'popUpMenuEx', expected: null },
    { method: 'execDialog', expected: 'cancel' },
    { method: 'mailGetAddrs', expected: undefined },
] as const;

const PICKED_CASES = [
    { method: 'exportAsFDF', index: 4, name: 'cPath', suppressed: undefined },
    { method: 'exportAsText', index: 2, name: 'cPath', suppressed: undefined },
    { method: 'exportAsXFDF', index: 3, name: 'cPath', suppressed: undefined },
    { method: 'exportXFAData', index: 0, name: 'cPath', suppressed: undefined },
    { method: 'importAnFDF', index: 0, name: 'cPath', suppressed: undefined },
    { method: 'importAnXFDF', index: 0, name: 'cPath', suppressed: undefined },
    { method: 'importXFAData', index: 0, name: 'cPath', suppressed: undefined },
    { method: 'importSound', index: 1, name: 'cDIPath', suppressed: undefined },
    { method: 'importIcon', index: 1, name: 'cDIPath', suppressed: 1 },
] as const;

const REQUIRED_CASES = [
    { method: 'importDataObject', index: 1, name: 'cDIPath' },
    { method: 'addEmbeddedFile', index: 0, name: 'cDIPath' },
    { method: 'readFileIntoStream', index: 0, name: 'cDIPath' },
] as const;

const FLAGGED_CASES = [
    { method: 'saveAs', index: 4, name: 'bPromptToOverwrite' },
    { method: 'submitForm', index: 12, name: 'cPassword' },
    { method: 'certifyInvisibleSign', index: 3, name: 'bUI' },
    { method: 'timestampSign', index: 2, name: 'bUI' },
    { method: 'encryptForRecipients', index: 2, name: 'bUI' },
    { method: 'encryptUsingPolicy', index: 3, name: 'bUI' },
    { method: 'embedDocAsDataObject', index: 3, name: 'bUI' },
    { method: 'getDataObjectContents', index: 1, name: 'bAllowAuth' },
    { method: 'signatureValidate', index: 1, name: 'bUI' },
    { method: 'login', index: 3, name: 'bUI' },
    { method: 'newUser', index: 4, name: 'bUI' },
    { method: 'connect', index: 1, name: 'bUI' },
    { method: 'search', index: 3, name: 'bUI' },
    { method: 'getSecurityPolicies', index: 0, name: 'bUI' },
    { method: 'importFromFile', index: 2, name: 'bUI' },
] as const;

const REFUSED_OBJECT_CASES = [
    { method: 'checkText', phrase: 'spelling dialog' },
    { method: 'customDictionaryExport', phrase: 'folder picker' },
    { method: 'chooseRecipientsDialog', phrase: 'recipients dialog' },
    { method: 'chooseSecurityPolicy', phrase: 'security policy dialog' },
] as const;

const MAIL_OBJECT_CASES = ['mailDoc', 'mailForm', 'mail'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecord = (value: unknown): value is Record<string, unknown> => (typeof value === 'object' || typeof value === 'function') && value !== null;

const prop = (owner: unknown, key: string): unknown => (isRecord(owner) ? Reflect.get(owner, key) : undefined);

const positional = (index: number, value: unknown): unknown[] => Array.makeBy(index + 1, (slot) => (slot === index ? value : undefined));

const makeTrackedHost = (methods: readonly string[], extra: Record<string, unknown> = {}) => {
    const call = vi.fn<(method: string, ...args: readonly unknown[]) => { readonly called: string; readonly count: number }>((method, ...args) => ({ called: method, count: args.length }));
    const target: Record<string, unknown> = {
        ...extra,
        ...Record.fromEntries(methods.map((method) => [method, (...args: readonly unknown[]) => call(method, ...args)])),
    };
    return { target, calls: () => call.mock.calls.map(([method]) => method) };
};

const catchRefusal = (run: () => unknown) =>
    Result.match(Result.try({ try: run, catch: Schema.decodeUnknownSync(Completion.cases.IllegalArgument) }), {
        onSuccess: () => assert.fail('expected refusal'),
        onFailure: (error) => error,
    });

const invokeMethod = (receiver: unknown, method: string, args: readonly unknown[]): unknown => {
    const fn = prop(receiver, method);
    assertTrue(Predicate.isFunction(fn), method);
    return Reflect.apply(fn, receiver, args);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each(ALWAYS_APP_CASES)('app.$method returns $expected without invoking real host', ({ method, expected }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: tracked.target });
    const wrappedApp = prop(root, 'app');

    assert.strictEqual(invokeMethod(wrappedApp, method, ['a']), expected);
    assert.deepStrictEqual(tracked.calls(), []);
});

it('app.alert maps nType return codes and populates oCheckbox.bAfterValue without invoking host', () => {
    const tracked = makeTrackedHost(['alert']);
    const { root } = suppressDialogs({ app: tracked.target });
    const wrappedApp = prop(root, 'app');

    assert.deepStrictEqual(
        [0, 1, 2, 3, 99, undefined].map((nType) => invokeMethod(wrappedApp, 'alert', ['msg', 0, nType])),
        [1, 2, 3, 2, 1, 1],
    );

    const checkbox = { cMsg: 'remember', bInitialValue: true };
    assert.strictEqual(invokeMethod(wrappedApp, 'alert', [{ cMsg: 'hello', nType: 2, oCheckbox: checkbox }]), 3);
    assert.strictEqual(prop(checkbox, 'bAfterValue'), true);

    const unchecked = { cMsg: 'remember', bInitialValue: false };
    assert.strictEqual(invokeMethod(wrappedApp, 'alert', ['hello', 0, 1, 'title', undefined, unchecked]), 2);
    assert.strictEqual(prop(unchecked, 'bAfterValue'), false);
    assert.deepStrictEqual(tracked.calls(), []);
});

it('app.mailMsg suppresses by default and forwards when bUI is false', () => {
    const tracked = makeTrackedHost(['mailMsg']);
    const { root } = suppressDialogs({ app: tracked.target });
    const wrappedApp = prop(root, 'app');

    assert.isUndefined(invokeMethod(wrappedApp, 'mailMsg', []));
    assert.isUndefined(invokeMethod(wrappedApp, 'mailMsg', [true, 'a@b.test']));
    assert.isUndefined(invokeMethod(wrappedApp, 'mailMsg', [{ bUI: true, cTo: 'a@b.test' }]));
    assert.deepStrictEqual(tracked.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedApp, 'mailMsg', [false, 'a@b.test']), { called: 'mailMsg', count: 2 });
    assert.deepStrictEqual(invokeMethod(wrappedApp, 'mailMsg', [{ bUI: false, cTo: 'a@b.test' }]), { called: 'mailMsg', count: 1 });
    assert.deepStrictEqual(tracked.calls(), ['mailMsg', 'mailMsg']);
});

it('app.execMenuItem refuses SaveAs and Open and forwards Copy and Object.prototype names', () => {
    const tracked = makeTrackedHost(['execMenuItem']);
    const { root } = suppressDialogs({ app: tracked.target });
    const wrappedApp = prop(root, 'app');

    assert.include(catchRefusal(() => invokeMethod(wrappedApp, 'execMenuItem', ['SaveAs'])).message, 'SaveAs opens a dialog');
    assert.include(catchRefusal(() => invokeMethod(wrappedApp, 'execMenuItem', [{ cMenuItem: 'Open' }])).message, 'Open opens a dialog');
    assert.deepStrictEqual(tracked.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedApp, 'execMenuItem', ['Copy']), { called: 'execMenuItem', count: 1 });
    assert.deepStrictEqual(invokeMethod(wrappedApp, 'execMenuItem', ['toString']), { called: 'execMenuItem', count: 1 });
    assert.deepStrictEqual(tracked.calls(), ['execMenuItem', 'execMenuItem']);
});

it('doc.closeDoc refuses dirty document unless bNoSave is true and forwards clean documents', () => {
    const dirty = makeTrackedHost(['closeDoc'], { dirty: true, path: '/tmp/draft.pdf' });
    const clean = makeTrackedHost(['closeDoc'], { dirty: false, path: '/tmp/clean.pdf' });
    const { root } = suppressDialogs({ app: {}, dirtyDoc: dirty.target, cleanDoc: clean.target });
    const wrappedDirty = prop(root, 'dirtyDoc');
    const wrappedClean = prop(root, 'cleanDoc');

    assert.include(catchRefusal(() => invokeMethod(wrappedDirty, 'closeDoc', [])).message, '/tmp/draft.pdf');
    assert.include(catchRefusal(() => invokeMethod(wrappedDirty, 'closeDoc', [{ bNoSave: false }])).message, 'bNoSave');
    assert.deepStrictEqual(dirty.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedDirty, 'closeDoc', [true]), { called: 'closeDoc', count: 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDirty, 'closeDoc', [{ bNoSave: true }]), { called: 'closeDoc', count: 1 });
    assert.deepStrictEqual(dirty.calls(), ['closeDoc', 'closeDoc']);

    assert.deepStrictEqual(invokeMethod(wrappedClean, 'closeDoc', []), { called: 'closeDoc', count: 0 });
    assert.deepStrictEqual(clean.calls(), ['closeDoc']);
});

it.each(PICKED_CASES)('object.$method suppresses without $name and forwards with positional or named $name', ({ method, index, name, suppressed }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.strictEqual(invokeMethod(wrappedDoc, method, []), suppressed);
    assert.strictEqual(invokeMethod(wrappedDoc, method, [{}]), suppressed);
    assert.deepStrictEqual(tracked.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, positional(index, '/tmp/out')), { called: method, count: index + 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, [{ [name]: '/tmp/out' }]), { called: method, count: 1 });
    assert.deepStrictEqual(tracked.calls(), [method, method]);
});

it('object.importTextData and object.exportDataObject enforce composed rules', () => {
    const tracked = makeTrackedHost(['importTextData', 'exportDataObject']);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.strictEqual(invokeMethod(wrappedDoc, 'importTextData', []), -1);
    assert.strictEqual(invokeMethod(wrappedDoc, 'importTextData', ['/tmp/rows.tsv']), -2);
    assert.strictEqual(invokeMethod(wrappedDoc, 'importTextData', [{ cPath: '/tmp/rows.tsv' }]), -2);
    assert.deepStrictEqual(tracked.calls(), []);
    assert.deepStrictEqual(invokeMethod(wrappedDoc, 'importTextData', ['/tmp/rows.tsv', 0]), { called: 'importTextData', count: 2 });

    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, 'exportDataObject', ['a', '/tmp/a', true])).message, 'bAllowAuth');
    assert.isUndefined(invokeMethod(wrappedDoc, 'exportDataObject', [{ cName: 'a', bAllowAuth: false }]));
    assert.deepStrictEqual(invokeMethod(wrappedDoc, 'exportDataObject', [{ cName: 'a', cDIPath: '/tmp/a', bAllowAuth: false }]), {
        called: 'exportDataObject',
        count: 1,
    });
    assert.deepStrictEqual(tracked.calls(), ['importTextData', 'exportDataObject']);
});

it.each(REQUIRED_CASES)('object.$method refuses missing $name and forwards when supplied', ({ method, index, name }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, method, [])).message, name);
    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, method, [{}])).message, name);
    assert.deepStrictEqual(tracked.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, positional(index, '/tmp/file.bin')), { called: method, count: index + 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, [{ [name]: '/tmp/file.bin' }]), { called: method, count: 1 });
    assert.deepStrictEqual(tracked.calls(), [method, method]);
});

it.each(FLAGGED_CASES)('object.$method refuses $name=true and forwards false or omitted', ({ method, index, name }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, method, positional(index, true))).message, name);
    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, method, [{ [name]: true }])).message, name);
    assert.deepStrictEqual(tracked.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, positional(index, false)), { called: method, count: index + 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, [{ [name]: false }]), { called: method, count: 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, []), { called: method, count: 0 });
    assert.deepStrictEqual(tracked.calls(), [method, method, method]);
});

it.each(MAIL_OBJECT_CASES)('object.%s suppresses unless bUI is false', (method) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.isUndefined(invokeMethod(wrappedDoc, method, []));
    assert.isUndefined(invokeMethod(wrappedDoc, method, [{ bUI: true }]));
    assert.deepStrictEqual(tracked.calls(), []);

    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, [false]), { called: method, count: 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDoc, method, [{ bUI: false }]), { called: method, count: 1 });
    assert.deepStrictEqual(tracked.calls(), [method, method]);
});

it.each(REFUSED_OBJECT_CASES)('object.$method unconditionally refuses ($phrase)', ({ method, phrase }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, method, [])).message, phrase);
    assert.deepStrictEqual(tracked.calls(), []);
});

it('object.addAnnot refuses file attachments requiring a picker and permits ordinary text annotation', () => {
    const tracked = makeTrackedHost(['addAnnot']);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });
    const wrappedDoc = prop(root, 'doc');

    assert.include(catchRefusal(() => invokeMethod(wrappedDoc, 'addAnnot', [{ type: 'FileAttachment' }])).message, 'cAttachmentPath');
    assert.deepStrictEqual(tracked.calls(), []);
    assert.deepStrictEqual(invokeMethod(wrappedDoc, 'addAnnot', [{ type: 'FileAttachment', cAttachmentPath: '/tmp/a.txt' }]), { called: 'addAnnot', count: 1 });
    assert.deepStrictEqual(invokeMethod(wrappedDoc, 'addAnnot', [{ type: 'Text' }]), { called: 'addAnnot', count: 1 });
    assert.deepStrictEqual(tracked.calls(), ['addAnnot', 'addAnnot']);
});

it('browseForFileToSubmit suppresses file selection and calls ordinary fields', () => {
    const tracked = makeTrackedHost(['browseForFileToSubmit'], { fileSelect: true });
    const plain = makeTrackedHost(['browseForFileToSubmit'], { fileSelect: false });
    const { root } = suppressDialogs({ app: {}, fileField: tracked.target, plainField: plain.target });

    assert.isUndefined(invokeMethod(prop(root, 'fileField'), 'browseForFileToSubmit', []));
    assert.deepStrictEqual(tracked.calls(), []);
    assert.deepStrictEqual(invokeMethod(prop(root, 'plainField'), 'browseForFileToSubmit', []), { called: 'browseForFileToSubmit', count: 0 });
    assert.deepStrictEqual(plain.calls(), ['browseForFileToSubmit']);
});

it.each([
    { label: 'icon picker', method: 'buttonImportIcon', args: [], expected: 1 },
    { label: 'interactive print', method: 'print', args: [true], expected: undefined },
    { label: 'full print parameters', method: 'print', args: [{ interactive: 0, constants: { interactionLevel: { full: 0, silent: 2 } } }], expected: undefined },
    { label: 'redaction confirmation', method: 'applyRedactions', args: [{ bShowConfirmation: true }], expected: false },
    { label: 'signature UI', method: 'signatureSign', args: [{ bUI: true }], expected: false },
    { label: 'numeric signature UI', method: 'signatureSign', args: [{ nUI: 1 }], expected: false },
    { label: 'import settings', method: 'importSettings', args: ['/tmp/s.xml'], expected: -1 },
    { label: 'spelling check', method: 'check', args: ['hello'], expected: false },
])('suppresses $label without calling the host', ({ method, args, expected }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });

    assert.strictEqual(invokeMethod(prop(root, 'doc'), method, args), expected);
    assert.deepStrictEqual(tracked.calls(), []);
});

it.each([
    { label: 'icon path', method: 'buttonImportIcon', args: ['/tmp/icon.pdf'] },
    { label: 'icon page', method: 'buttonImportIcon', args: [{ nPage: 0 }] },
    { label: 'non-interactive print', method: 'print', args: [false] },
    { label: 'silent print parameters', method: 'print', args: [{ interactive: 2, constants: { interactionLevel: { full: 0, silent: 2 } } }] },
    { label: 'named silent print parameters', method: 'print', args: [{ printParams: { interactive: 2, constants: { interactionLevel: { full: 0, silent: 2 } } } }] },
    { label: 'redaction without confirmation', method: 'applyRedactions', args: [{ bShowConfirmation: false }] },
    { label: 'non-interactive signature', method: 'signatureSign', args: [{ bUI: false, nUI: 0 }] },
])('forwards $label to the host', ({ method, args }) => {
    const tracked = makeTrackedHost([method]);
    const { root } = suppressDialogs({ app: {}, doc: tracked.target });

    assert.deepStrictEqual(invokeMethod(prop(root, 'doc'), method, args), { called: method, count: 1 });
    assert.deepStrictEqual(tracked.calls(), [method]);
});

it('preserves membrane identity, unwraps setters and cyclic plain objects, bridges callbacks, and supports constructors', () => {
    const accept = vi.fn<(payload: unknown) => unknown>((payload) => payload);
    class Report {
        readonly title: string;
        constructor(title: string) {
            this.title = title;
        }
    }
    const doc: { value: unknown; readonly accept: (payload: unknown) => unknown; readonly runCallback: (cb: (arg: unknown) => unknown) => unknown; readonly list: () => readonly unknown[] } = {
        value: undefined,
        accept,
        runCallback: (cb: (arg: unknown) => unknown) => cb(doc),
        list: () => [doc],
    };
    const { root, wrap, unwrap } = suppressDialogs({ app: {}, doc, Report });
    const wrappedDoc = prop(root, 'doc');
    const wrappedReport = prop(root, 'Report');

    assert.strictEqual(wrap(doc), wrappedDoc);
    assert.strictEqual(unwrap(wrappedDoc), doc);
    assert.strictEqual(unwrap('primitive'), 'primitive');

    assertTrue(isRecord(wrappedDoc));
    Reflect.set(wrappedDoc, 'value', wrappedDoc);
    assert.strictEqual(doc.value, doc);

    const cyclic: Record<string, unknown> = { label: 'node', target: wrappedDoc };
    cyclic['self'] = cyclic;
    invokeMethod(wrappedDoc, 'accept', [cyclic]);
    assert.strictEqual(accept.mock.calls.length, 1);
    const [[passed] = []] = accept.mock.calls;
    assert.notStrictEqual(passed, cyclic);
    assert.strictEqual(prop(passed, 'label'), 'node');
    assert.strictEqual(prop(passed, 'target'), doc);
    assert.strictEqual(prop(passed, 'self'), passed);

    const callbackResult = invokeMethod(wrappedDoc, 'runCallback', [(seen: unknown) => seen === wrappedDoc]);
    assert.strictEqual(callbackResult, true);

    assert.deepStrictEqual(invokeMethod(wrappedDoc, 'list', []), [wrappedDoc]);

    assertTrue(Predicate.isFunction(wrappedReport));
    const constructed: unknown = Reflect.construct(wrappedReport, ['Q4']);
    assert.strictEqual(prop(constructed, 'title'), 'Q4');
    assert.instanceOf(unwrap(constructed), Report);
});

it('preserves native receiver, forwards distinct arguments and returns callback results to the host', () => {
    const outer = vi.fn<(this: unknown, left: unknown, right: unknown) => unknown>(function combine(this: unknown, left, right) {
        return { receiver: this, left, right };
    });
    const callback = vi.fn<(this: unknown, received: unknown) => unknown>(function receive(this: unknown, received) {
        return { receiver: this, received };
    });
    const doc = { name: 'layout.pdf', combine: outer, call: (cb: (this: unknown, value: unknown) => unknown) => cb.call(doc, doc) };
    const { root, unwrap } = suppressDialogs({ app: {}, doc });
    const wrappedDoc = prop(root, 'doc');

    const result = invokeMethod(wrappedDoc, 'combine', ['left', 42]);
    assert.deepStrictEqual(outer.mock.calls, [['left', 42]]);
    assert.strictEqual(outer.mock.contexts[0], doc);
    assert.strictEqual(prop(result, 'receiver'), wrappedDoc);
    assert.strictEqual(prop(result, 'left'), 'left');
    assert.strictEqual(prop(result, 'right'), 42);

    const returned = unwrap(invokeMethod(wrappedDoc, 'call', [callback]));
    assert.strictEqual(callback.mock.contexts[0], wrappedDoc);
    assert.deepStrictEqual(callback.mock.calls, [[wrappedDoc]]);
    assert.strictEqual(prop(returned, 'receiver'), doc);
    assert.strictEqual(prop(returned, 'received'), doc);
});

it.effect(
    'AcrobatEnvelope wraps program, host, and suppressDialogs in ES5 VM returning Completion.UriComponent',
    Effect.fnUntraced(function* () {
        const [host, dialogs] = yield* Effect.all([
            Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, 'host bundle') }),
            Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/acrobat/suppress-dialogs.es5', 'dialogs'), catch: (cause) => new Cause.UnknownError(cause, 'dialog bundle') }),
        ]);
        const sandbox = {
            app: {
                alert: () => {
                    throw new Error('real alert must not run');
                },
                execMenuItem: () => {
                    throw new Error('real execMenuItem must not run');
                },
            },
            event: {},
            security: {},
            spell: {},
            util: {},
            Report: {},
            docName: 'spec.pdf',
        };

        const lowered = yield* ExtendScript.lower(AcrobatEnvelope.program('function () { return { alert: app.alert("hi", 0, 2), name: this.docName }; }'), 'body.ts', { targets: AcrobatEnvelope.engine });
        const okScript = AcrobatEnvelope.wrap(lowered.code, host, dialogs);
        const okDecoded = yield* UxpHostFixture.runVmDecoded(okScript, Completion.UriComponent, { sandbox, es5: true });
        assert.deepStrictEqual(okDecoded.result, { _tag: 'Value', value: { result: { alert: 3, name: 'spec.pdf' } } });

        const refused = yield* ExtendScript.lower(AcrobatEnvelope.program('function () { return app.execMenuItem("SaveAs"); }'), 'refused.ts', { targets: AcrobatEnvelope.engine });
        const refusedScript = AcrobatEnvelope.wrap(refused.code, host, dialogs);
        const refusedDecoded = yield* UxpHostFixture.runVmDecoded(refusedScript, Completion.UriComponent, { sandbox, es5: true });
        assert.deepStrictEqual(refusedDecoded.result, { _tag: 'IllegalArgument', message: 'execMenuItem SaveAs opens a dialog' });
    }),
);
