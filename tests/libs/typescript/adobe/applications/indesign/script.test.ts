import { runInNewContext } from 'node:vm';
import { assert, it } from '@effect/vitest';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { InDesignScript } from '@rasm/indesign/script.node';
import { ObjectModelError } from '@rasm/object-model/errors';
import { hostRequire } from '@rasm/testing-adobe/host-require';
import { Array, Cause, Context, Effect, Formatter, Function, Layer, Option, Result, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const LABEL = 'Run suite body';

// --- [OPERATIONS] ----------------------------------------------------------------------

const scripted = Effect.fnUntraced(function* (body: string, ran: (step: () => void) => void, denied: boolean = false) {
    const envelope = InDesignScript.envelope({ host: yield* HostLibrary });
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
    const restored: unknown = runInNewContext(`const original = () => 'previous stack'; Error.prepareStackTrace = original;\n${envelope.wrap(`(function body() {\n${body}\n})`, LABEL)}\nError.prepareStackTrace === original;`, { require: hostRequire(denied ? { uxp } : { uxp, indesign }) });
    const answers = yield* Effect.forEach(setResult.mock.calls, ([reply]) => Effect.result(decodeReply(reply)));
    return { steps: undo.mock.calls.flat(), answers, level: scriptPreferences.userInteractionLevel, restored };
});
const decodeReply = ExtendScript.decode(Schema.Struct({ result: Schema.Json }), LABEL);
const refused = (answers: Effect.Success<ReturnType<typeof scripted>>['answers']) => Effect.fromOption(Array.head(answers)).pipe(Effect.flatMap(Effect.fromResult), Effect.flip, Effect.filterOrFail(Schema.is(ObjectModelError)));

// --- [FIXTURES] ------------------------------------------------------------------------

const PAGE = { constructorName: 'Page', isValid: true, name: '1', toSpecifier: () => '/document[@id=1]//page[@id=205]' };
const CLOSED = { constructorName: 'Page', isValid: false, name: 'gone', toSpecifier: () => '/document[@id=1]//page[@id=206]' };

class HostLibrary extends Context.Service<HostLibrary, string>()('@rasm/test-indesign/script.test/HostLibrary') {}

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

it.layer(Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, Formatter.format(cause)) }).pipe(Layer.effect(HostLibrary)))('InDesign do script body', (methods) => {
    methods.effect(
        'runs as one undo step under its caller label with dialogs off, restores interaction level, and answers its value',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* scripted('return 7;', ran), { steps: [{ options: ['UXPSCRIPT', [], 'ENTIRE_SCRIPT', LABEL], level: 'NEVER_INTERACT' }], answers: [Result.succeed({ result: 7 })], level: 'INTERACT_WITH_ALL', restored: true });
        }),
    );

    methods.effect.each([
        { body: "return require('indesign').app.page;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=205]', valid: true, name: '1' } },
        { body: "return require('indesign').app.closed;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=206]', valid: false } },
        { body: "return Object.defineProperty({ constructorName: 'Page', isValid: true, name: 'unknown' }, 'toSpecifier', { value() { throw new Error('stale'); } });", result: { constructorName: 'Page', isValid: true, name: 'unknown' } },
    ])('answers the serializable result of $body', ({ body, result }) =>
        Effect.gen(function* () {
            const { answers } = yield* scripted(body, ran);
            assert.deepStrictEqual<unknown>(answers, [Result.succeed({ result })]);
        }),
    );

    methods.effect(
        'answers what body threw at its body line in place of host rollback error, and restores interaction level',
        Effect.fnUntraced(function* () {
            const seen = vi.fn<(error: unknown) => void>();
            const { answers, level, restored } = yield* scripted("const first = 1;\nthrow new Error('boom ' + first);", rolledBack(seen));
            const { reason, subject } = yield* refused(answers);
            assert.deepStrictEqual([subject, reason, level, seen.mock.calls.length, restored], [`${LABEL}: boom 1`, { _tag: 'Thrown', line: Option.some(5) }, 'INTERACT_WITH_ALL', 1, true]);
        }),
    );

    methods.effect(
        'answers error number host error carries beside its message and body line',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted("const number = 30_477;\nthrow Object.assign(new Error('Invalid value for set property'), { number });", rolledBack());
            assert.deepStrictEqual(Struct.pick(yield* refused(answers), ['subject', 'number', 'reason']), { subject: `${LABEL}: Invalid value for set property`, number: Option.some(30_477), reason: { _tag: 'Thrown', line: Option.some(5) } });
        }),
    );

    methods.effect(
        'refuses a body returning a promise without leaking its rejection',
        Effect.fnUntraced(function* () {
            const { answers, restored } = yield* scripted('return Promise.reject(new Error("rejected"));', ran);
            assert.deepStrictEqual([(yield* refused(answers)).reason, restored], [{ _tag: 'Invalid' }, true]);
        }),
    );

    methods.effect(
        'answers a host module that fails to load as refused, without running an undo step',
        Effect.fnUntraced(function* () {
            const { answers, steps, restored } = yield* scripted('return 7;', ran, true);
            assert.deepStrictEqual([(yield* refused(answers)).reason, steps, restored], [{ _tag: 'Refused' }, [], true]);
        }),
    );

    methods.effect(
        'refuses, with no value, when the host returns before it ran the body',
        Effect.fnUntraced(function* () {
            const { answers } = yield* scripted('return 7;', Function.constVoid);
            assert.deepStrictEqual((yield* refused(answers)).reason, { _tag: 'Refused' });
        }),
    );
});
