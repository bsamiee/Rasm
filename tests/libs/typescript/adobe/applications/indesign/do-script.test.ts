import { runInNewContext } from 'node:vm';
import { assert, it } from '@effect/vitest';
import { Completion } from '@rasm/extendscript/completion';
import { bundleScript } from '@rasm/extendscript/vite';
import { DoScriptEnvelope } from '@rasm/indesign/scripting/do-script';
import { Array, Cause, Context, Effect, Formatter, Function, Layer, Option, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LABEL = 'Run suite body';
const PAGE = { constructorName: 'Page', isValid: true, name: '1', toSpecifier: () => '/document[@id=1]//page[@id=205]' };
const CLOSED = { constructorName: 'Page', isValid: false, name: 'gone', toSpecifier: () => '/document[@id=1]//page[@id=206]' };

// --- [SERVICES] ------------------------------------------------------------------------

class HostLibrary extends Context.Service<HostLibrary, string>()('@rasm/test-indesign/do-script.test/HostLibrary') {
    static readonly layer = Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) }).pipe(Layer.effect(HostLibrary));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scripted = Effect.fnUntraced(function* (body: string, ran: (step: () => void) => void) {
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
    runInNewContext(DoScriptEnvelope.wrap(`(function body() {\n${body}\n})`, host, LABEL), { require: (id: string) => Option.getOrThrowWith(Option.fromUndefinedOr({ uxp, indesign }[id]), () => new Error(`Cannot find module '${id}'`)) });
    const answers = yield* Effect.forEach(replies, (reply) => Schema.decodeEffect(Completion.UriComponent)(reply));
    return { steps, answers, level: scriptPreferences.userInteractionLevel };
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
            assert.deepStrictEqual(yield* scripted('return 7;', ran), { steps: [{ options: ['UXPSCRIPT', [], 'ENTIRE_SCRIPT', LABEL], level: 'NEVER_INTERACT' }], answers: [{ _tag: 'Value', value: { result: 7 } }], level: 'INTERACT_WITH_ALL' });
        }),
    );

    methods.effect(
        'answers returned InDesign object as its type, specifier, validity, and valid one by name, and plain object as itself',
        Effect.fnUntraced(function* () {
            const [page, closed, plain] = yield* Effect.all([scripted("return require('indesign').app.page;", ran), scripted("return require('indesign').app.closed;", ran), scripted('return { held: [1, "two"] };', ran)]);
            assert.deepStrictEqual(
                [page.answers, closed.answers, plain.answers],
                [
                    [{ _tag: 'Value', value: { result: { type: 'Page', specifier: '/document[@id=1]//page[@id=205]', valid: true, name: '1' } } }],
                    [{ _tag: 'Value', value: { result: { type: 'Page', specifier: '/document[@id=1]//page[@id=206]', valid: false } } }],
                    [{ _tag: 'Value', value: { result: { held: [1, 'two'] } } }],
                ],
            );
        }),
    );

    methods.effect(
        'answers what body threw at its body line in place of host rollback error, and restores interaction level',
        Effect.fnUntraced(function* () {
            const seen: unknown[] = [];
            const { answers, level } = yield* scripted("const first = 1;\nthrow new Error('boom ' + first);", rolledBack(seen));
            assert.deepStrictEqual([answers, level, seen.length], [[{ _tag: 'Thrown', message: 'boom 1', line: 3 + DoScriptEnvelope.offset }], 'INTERACT_WITH_ALL', 1]);
        }),
    );

    methods.effect(
        'answers error number host error carries beside its message and body line',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted("const number = 30_477;\nthrow Object.assign(new Error('Invalid value for set property'), { number });", rolledBack([]));
            assert.deepStrictEqual(answers, [{ _tag: 'Thrown', message: 'Invalid value for set property', number: 30_477, line: 3 + DoScriptEnvelope.offset }]);
        }),
    );

    methods.effect(
        'refuses body returning promise',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted('return Promise.resolve(7);', ran);
            assert.deepStrictEqual(Array.map(answers, Struct.get('_tag')), ['IllegalArgument']);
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
