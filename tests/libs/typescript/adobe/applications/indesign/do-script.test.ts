import { assert, it } from '@effect/vitest';
import { Completion } from '@rasm/extendscript/completion';
import { bundleScript } from '@rasm/extendscript/vite';
import { DoScriptEnvelope } from '@rasm/indesign/scripting/do-script';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Cause, Context, Effect, Formatter, Function, Layer, Option, Record, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABEL = 'Run suite body';
const PAGE = { constructorName: 'Page', isValid: true, name: '1', toSpecifier: () => '/document[@id=1]//page[@id=205]' };
const CLOSED = { constructorName: 'Page', isValid: false, name: 'gone', toSpecifier: () => '/document[@id=1]//page[@id=206]' };

// --- [SERVICES] ------------------------------------------------------------------------

class HostLibrary extends Context.Service<HostLibrary, string>()('@rasm/test-indesign/do-script.test/HostLibrary') {
    static readonly layer = Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) }).pipe(Layer.effect(HostLibrary));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scripted = Effect.fnUntraced(function* (body: string, ran: (step: () => void) => void, denied: boolean = false) {
    const host = yield* HostLibrary;
    const steps: { readonly options: readonly unknown[]; readonly level: unknown }[] = [];
    const replies: string[] = [];
    const scriptPreferences = { userInteractionLevel: 'INTERACT_WITH_ALL' };
    const indesign = {
        app: {
            scriptPreferences,
            doScript: (step: () => void, ...options: readonly unknown[]): void => {
                steps.push({ options, level: scriptPreferences.userInteractionLevel });
                ran(step);
            },
            page: PAGE,
            closed: CLOSED,
        },
        ScriptLanguage: { UXPSCRIPT: 'UXPSCRIPT' },
        UndoModes: { ENTIRE_SCRIPT: 'ENTIRE_SCRIPT' },
        UserInteractionLevels: { NEVER_INTERACT: 'NEVER_INTERACT' },
    };
    const uxp = { script: { setResult: (reply: string) => replies.push(reply) } };
    const { result } = yield* UxpHostFixture.runVm(`const original = () => 'previous stack'; Error.prepareStackTrace = original;\n${DoScriptEnvelope.wrap(`(function body() {\n${body}\n})`, host, LABEL)}\nError.prepareStackTrace === original;`, {
        sandbox: { require: (id: string) => Record.get<string, unknown>(denied ? { uxp } : { uxp, indesign }, id).pipe(Option.getOrThrowWith(() => new Error(`Cannot find module '${id}'`))) },
    });
    const answers = yield* Effect.forEach(replies, (reply) => Schema.decodeEffect(Completion.UriComponent)(reply));
    return { steps, answers, level: scriptPreferences.userInteractionLevel, restored: result };
});
const rolledBack =
    (seen: unknown[]) =>
    (step: () => void): void =>
        Result.match(Result.try(step), {
            onSuccess: Function.constVoid,
            onFailure: (error) => {
                seen.push(error);
                throw new Error('Uncaught JavaScript exception', { cause: error });
            },
        });
const ran = (step: () => void): void => {
    step();
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(HostLibrary.layer)('InDesign do script body', (methods) => {
    methods.effect(
        'runs as one undo step under its caller label with dialogs off, restores interaction level, and answers its value',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* scripted('return 7;', ran), { steps: [{ options: ['UXPSCRIPT', [], 'ENTIRE_SCRIPT', LABEL], level: 'NEVER_INTERACT' }], answers: [{ _tag: 'Value', value: { result: 7 } }], level: 'INTERACT_WITH_ALL', restored: true });
        }),
    );

    methods.effect.each([
        { body: "return require('indesign').app.page;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=205]', valid: true, name: '1' } },
        { body: "return require('indesign').app.closed;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=206]', valid: false } },
        { body: 'return { held: [1, "two"] };', result: { held: [1, 'two'] } },
        { body: "return Object.defineProperty({ constructorName: 'Page', isValid: true, name: 'unknown' }, 'toSpecifier', { value() { throw new Error('stale'); } });", result: { constructorName: 'Page', isValid: true, name: 'unknown' } },
    ])('answers the serializable result of $body', ({ body, result }) =>
        Effect.gen(function* () {
            const { answers } = yield* scripted(body, ran);
            assert.deepStrictEqual(answers, [{ _tag: 'Value', value: { result } }]);
        }),
    );

    methods.effect(
        'answers what body threw at its body line in place of host rollback error, and restores interaction level',
        Effect.fnUntraced(function* () {
            const seen: unknown[] = [];
            const { answers, level, restored } = yield* scripted("const first = 1;\nthrow new Error('boom ' + first);", rolledBack(seen));
            assert.deepStrictEqual([answers, level, seen.length, restored], [[{ _tag: 'Thrown', message: 'boom 1', line: 5 }], 'INTERACT_WITH_ALL', 1, true]);
            const failure = yield* Schema.decodeUnknownEffect(Completion.cases.Thrown)(answers[0]);
            assert.strictEqual((failure.line ?? 0) - DoScriptEnvelope.offset, 3);
        }),
    );

    methods.effect(
        'answers error number host error carries beside its message and body line',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted("const number = 30_477;\nthrow Object.assign(new Error('Invalid value for set property'), { number });", rolledBack([]));
            assert.deepStrictEqual(answers, [{ _tag: 'Thrown', message: 'Invalid value for set property', number: 30_477, line: 5 }]);
        }),
    );

    methods.effect.each(['Promise.resolve(7)', 'Promise.reject(new Error("rejected"))'])('refuses synchronous bodies returning %s without leaking an unhandled rejection', (promise) =>
        Effect.gen(function* () {
            const { answers, restored } = yield* scripted(`return ${promise};`, ran);
            assert.deepStrictEqual(answers, [{ _tag: 'IllegalArgument', message: 'body returned a promise: do script runs synchronously' }]);
            assert.strictEqual(restored, true);
        }),
    );
    methods.effect('uses the outer catch to answer a failed host module load', () =>
        Effect.gen(function* () {
            const { answers, steps, restored } = yield* scripted('return 7;', ran, true);
            assert.deepStrictEqual(answers, [{ _tag: 'Thrown', message: "Cannot find module 'indesign'" }]);
            assert.deepStrictEqual(steps, []);
            assert.strictEqual(restored, true);
        }),
    );

    methods.effect(
        'answers failure when host returns before it ran step',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted('return 7;', Function.constVoid);
            assert.deepStrictEqual(answers, [{ _tag: 'Thrown', message: 'doScript returned before its function ran' }]);
        }),
    );
});
