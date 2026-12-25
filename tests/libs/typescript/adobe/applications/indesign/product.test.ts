import { runInNewContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { InDesignProduct } from '@rasm/indesign/product.node';
import { ObjectModelError } from '@rasm/object-model/errors';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Effect, Function, Option, Path, Result, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const scripted = Effect.fnUntraced(function* (body: string, ran: (step: () => void) => void, denied: boolean = false) {
    const script = yield* InDesignProduct.script.engine.compile(body);
    const undo = vi.fn<(step: { readonly options: readonly unknown[]; readonly level: unknown }) => void>();
    const setResult = vi.fn<(reply: string) => void>();
    const scriptPreferences = { userInteractionLevel: 'INTERACT_WITH_ALL' };
    const indesign = {
        app: {
            scriptPreferences,
            doScript: (step: () => void, ...options: readonly unknown[]): void => {
                undo({ options, level: scriptPreferences.userInteractionLevel });
                ran(step);
            },
            page: PAGE,
            closed: CLOSED,
        },
        ScriptLanguage: { UXPSCRIPT: 'UXPSCRIPT' },
        UndoModes: { ENTIRE_SCRIPT: 'ENTIRE_SCRIPT' },
        UserInteractionLevels: { NEVER_INTERACT: 'NEVER_INTERACT' },
    };
    const uxp = { script: { setResult } };
    const restored: unknown = runInNewContext(`const original = () => 'previous stack'; Error.prepareStackTrace = original;\n${script.source.text}\nError.prepareStackTrace === original;`, { require: fakeRequire(denied ? { uxp } : { uxp, indesign }) });
    const answers = yield* Effect.forEach(setResult.mock.calls, ([reply]) => Effect.result(script.decode(Schema.Json)(reply)));
    return { steps: undo.mock.calls.flat(), answers, level: scriptPreferences.userInteractionLevel, restored };
});
const refused = (answers: Effect.Success<ReturnType<typeof scripted>>['answers']) => Effect.fromOption(Array.head(answers)).pipe(Effect.flatMap(Effect.fromResult), Effect.flip, Effect.filterOrFail(Schema.is(ObjectModelError)));

const readTools = Effect.fnUntraced(function* (sets: Parameters<typeof temporaryFolder>[0]) {
    const path = yield* Path.Path;
    const root = yield* temporaryFolder(sets);
    const url = yield* path.toFileUrl(path.join(root, 'Adobe InDesign 2027 (Beta).app/'));
    const { tools } = yield* InDesignProduct.tools({ url, urlSchemes: Option.none(), version: Option.none(), build: Option.none() });
    return [...tools];
}, Effect.provide(AdobeInstallation.layer()));

// --- [FIXTURES] ------------------------------------------------------------------------

const PAGE = { constructorName: 'Page', isValid: true, name: '1', toSpecifier: () => '/document[@id=1]//page[@id=205]' };
const CLOSED = { constructorName: 'Page', isValid: false, name: 'gone', toSpecifier: () => '/document[@id=1]//page[@id=206]' };

const rolledBack =
    (observe: (error: unknown) => void = Function.constVoid) =>
    (step: () => void): void =>
        Result.match(Result.try(step), {
            onSuccess: Function.constVoid,
            onFailure: (error) => {
                observe(error);
                throw new Error('Uncaught JavaScript exception', { cause: error });
            },
        });
const ran = (step: () => void): void => {
    step();
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('InDesignProduct', (suite) => {
    // --- [SCRIPT]

    suite.effect(
        'runs as one undo step under its caller label with dialogs off, restores interaction level, and answers its value',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* scripted('return 7;', ran), { steps: [{ options: ['UXPSCRIPT', [], 'ENTIRE_SCRIPT', 'Run return 7;'], level: 'NEVER_INTERACT' }], answers: [Result.succeed(Option.some(7))], level: 'INTERACT_WITH_ALL', restored: true });
        }),
    );

    suite.effect.each([
        { body: "return require('indesign').app.page;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=205]', valid: true, name: '1' } },
        { body: "return require('indesign').app.closed;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=206]', valid: false } },
        { body: "return Object.defineProperty({ constructorName: 'Page', isValid: true, name: 'unknown' }, 'toSpecifier', { value() { throw new Error('stale'); } });", result: { constructorName: 'Page', isValid: true, name: 'unknown' } },
    ])('answers the serializable result of $body', ({ body, result }) =>
        Effect.gen(function* () {
            const { answers } = yield* scripted(body, ran);
            assert.deepStrictEqual<unknown>(answers, [Result.succeed(Option.some(result))]);
        }),
    );

    suite.effect(
        'answers what a function of the body threw, at the line of its throw, in place of the rollback error of the host, and restores interaction level',
        Effect.fnUntraced(function* () {
            const seen = vi.fn<(error: unknown) => void>();
            const { answers, level, restored } = yield* scripted("const raise = () => {\n    throw new Error('boom');\n};\nraise();", rolledBack(seen));
            const { reason, subject } = yield* refused(answers);
            assert.deepStrictEqual([subject, reason, level, seen.mock.calls.length, restored], ['Run const raise = () => {: boom', { _tag: 'Thrown', line: Option.some(2) }, 'INTERACT_WITH_ALL', 1, true]);
        }),
    );

    suite.effect(
        'answers error number host error carries beside its message and body line',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted("const number = 30_477;\nthrow Object.assign(new Error('Invalid value for set property'), { number });", rolledBack());
            assert.deepStrictEqual(Struct.pick(yield* refused(answers), ['subject', 'number', 'reason']), { subject: 'Run const number = 30_477;: Invalid value for set property', number: Option.some(30_477), reason: { _tag: 'Thrown', line: Option.some(2) } });
        }),
    );

    suite.effect(
        'refuses a body returning a promise without leaking its rejection',
        Effect.fnUntraced(function* () {
            const { answers, restored } = yield* scripted('return Promise.reject(new Error("rejected"));', ran);
            assert.deepStrictEqual([(yield* refused(answers)).reason, restored], [{ _tag: 'Invalid' }, true]);
        }),
    );

    suite.effect(
        'answers a host module that fails to load as thrown at no line of the body, without running an undo step',
        Effect.fnUntraced(function* () {
            const { answers, steps, restored } = yield* scripted('return 7;', ran, true);
            assert.deepStrictEqual([(yield* refused(answers)).reason, steps, restored], [{ _tag: 'Thrown', line: Option.none() }, [], true]);
        }),
    );

    suite.effect(
        'refuses, with no value, when the host returns before it ran the body',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted('return 7;', Function.constVoid);
            assert.deepStrictEqual((yield* refused(answers)).reason, { _tag: 'Thrown', line: Option.none() });
        }),
    );

    // --- [TOOLS]

    suite.effect(
        'reads the default context bindings under their summed action id, the first where an action has two, leaving out one no Mac key matches',
        Effect.fnUntraced(function* () {
            const tools = yield* readTools({
                'Presets/InDesign Shortcut Sets/en_AE/Default.indk': `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<shortcut-set platform="mac" file-version="4" application-version="4.0" build-number="50">
	<shortcut><action-id value="0x5F00 + 30" name="kPageToolActionID"></action-id><context>DefaultContext</context><string>Shift+P</string></shortcut>
	<shortcut><action-id value="0xa500 + 8" name="kTrackChangesNextMenuMAID"></action-id><context>TextContext</context><string>Cmd+#Keyboard_Page Down</string></shortcut>
	<shortcut><action-id value="0x2b00 + 16" name="kClearFillStrokeToolActionID"></action-id><context>DefaultContext</context><string>/</string></shortcut>
	<shortcut><action-id value="0x2b00 + 16" name="kClearFillStrokeToolActionID"></action-id><context>DefaultContext</context><string>#Keyboard_Num /</string></shortcut>
	<shortcut><action-id value="0x100 + 16" name="kClearActionID"></action-id><context>DefaultContext</context><string>Cmd+#Keyboard_Del_Mac</string></shortcut>
	<shortcut><action-id value="0x5f00 + 12" name="kShowRulersActionID"></action-id><context>DefaultContext</context><string>#Keyboard_F21</string></shortcut>
	<shortcut><action-id value="0x5f00 + 11" name="kShowFrameEdgeActionID"></action-id><context>DefaultContext</context><string>Ctrl+Cmd+H</string></shortcut>
</shortcut-set>`,
            });
            assert.sameDeepMembers<unknown>(tools, [
                ['24350', { shortcut: { key: 'p', modifiers: ['shift'] } }],
                ['11024', { shortcut: { key: '/', modifiers: [] } }],
                ['272', { shortcut: { key: 'forwardDelete', modifiers: ['command'] } }],
                ['24331', { shortcut: { key: 'h', modifiers: ['control', 'command'] } }],
            ]);
        }),
    );
});
