import { runInNewContext } from 'node:vm';
import { assert, describe, it } from '@effect/vitest';
import { InDesignProduct } from '@rasm/indesign/product.node';
import { ObjectModelError } from '@rasm/object-model/errors';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { Array, Effect, Function, Option, Result, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runScript = Effect.fnUntraced(function* (body: string, callStep: (step: () => void) => void, withoutHostModule: boolean = false) {
    const script = yield* InDesignProduct.script.compiler.compile(body);
    const undo = vi.fn<(step: { readonly options: readonly unknown[]; readonly preferences: unknown }) => void>();
    const setResult = vi.fn<(reply: string) => void>();
    const scriptPreferences = { ...PREFERENCES };
    const indesign = {
        app: {
            scriptPreferences,
            doScript: (step: () => void, ...options: readonly unknown[]): void => {
                undo({ options, preferences: { ...scriptPreferences } });
                callStep(step);
            },
            page: PAGE,
            closed: CLOSED,
        },
        ScriptLanguage: { UXPSCRIPT: 'UXPSCRIPT' },
        UndoModes: { ENTIRE_SCRIPT: 'ENTIRE_SCRIPT' },
        MeasurementUnits: { POINTS: 'POINTS' },
        UserInteractionLevels: { NEVER_INTERACT: 'NEVER_INTERACT' },
    };
    const uxp = { script: { setResult } };
    const restored: unknown = runInNewContext(`const original = () => 'previous stack'; Error.prepareStackTrace = original;\n${script.source.text}\nError.prepareStackTrace === original;`, { require: fakeRequire(withoutHostModule ? { uxp } : { uxp, indesign }) });
    const answers = yield* Effect.forEach(setResult.mock.calls, ([reply]) => Effect.result(script.decode(Schema.Json)(reply)));
    return { steps: undo.mock.calls.flat(), answers, preferences: scriptPreferences, restored };
});
const takeFailure = (answers: Effect.Success<ReturnType<typeof runScript>>['answers']) => Effect.fromOption(Array.head(answers)).pipe(Effect.flatMap(Effect.fromResult), Effect.flip, Effect.filterOrFail(Schema.is(ObjectModelError)));

// --- [FIXTURES] ------------------------------------------------------------------------

const PREFERENCES = { enableRedraw: true, measurementUnit: 'MILLIMETERS', userInteractionLevel: 'INTERACT_WITH_ALL' };
const PAGE = { constructorName: 'Page', isValid: true, name: '1', toSpecifier: () => '/document[@id=1]//page[@id=205]' };
const CLOSED = { constructorName: 'Page', isValid: false, name: 'gone', toSpecifier: () => '/document[@id=1]//page[@id=206]' };

const rollBackOnThrow =
    (observe: (error: unknown) => void = Function.constVoid) =>
    (step: () => void): void =>
        Result.match(Result.try(step), {
            onSuccess: Function.constVoid,
            onFailure: (error) => {
                observe(error);
                throw new Error('Uncaught JavaScript exception', { cause: error });
            },
        });
const runStep = (step: () => void): void => {
    step();
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('InDesignProduct', () => {
    it.effect(
        'runs as one undo step under its caller label in points with dialogs and redraw off, restores the preferences, and answers its value',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* runScript('return 7;', runStep), {
                steps: [{ options: ['UXPSCRIPT', [], 'ENTIRE_SCRIPT', 'Run return 7;'], preferences: { enableRedraw: false, measurementUnit: 'POINTS', userInteractionLevel: 'NEVER_INTERACT' } }],
                answers: [Result.succeed(Option.some(7))],
                preferences: PREFERENCES,
                restored: true,
            });
        }),
    );

    it.effect.each([
        { body: "return require('indesign').app.page;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=205]', valid: true, name: '1' } },
        { body: "return require('indesign').app.closed;", result: { type: 'Page', specifier: '/document[@id=1]//page[@id=206]', valid: false } },
        { body: "return Object.defineProperty({ constructorName: 'Page', isValid: true, name: 'unknown' }, 'toSpecifier', { value() { throw new Error('stale'); } });", result: { constructorName: 'Page', isValid: true, name: 'unknown' } },
    ])('answers the serializable result of $body', ({ body, result }) =>
        Effect.gen(function* () {
            const { answers } = yield* runScript(body, runStep);
            assert.deepStrictEqual<unknown>(answers, [Result.succeed(Option.some(result))]);
        }),
    );

    it.effect(
        'answers what a function of the body threw, at the line of its throw, in place of the rollback error of the host, and restores the preferences',
        Effect.fnUntraced(function* () {
            const observe = vi.fn<(error: unknown) => void>();
            const { answers, preferences, restored } = yield* runScript("const raise = () => {\n    throw new Error('boom');\n};\nraise();", rollBackOnThrow(observe));
            const { reason, subject } = yield* takeFailure(answers);
            assert.deepStrictEqual([subject, reason, preferences, observe.mock.calls.length, restored], ['Run const raise = () => {: boom', { _tag: 'Thrown', line: Option.some(2) }, PREFERENCES, 1, true]);
        }),
    );

    it.effect(
        'answers error number host error carries beside its message and body line',
        Effect.fnUntraced(function* () {
            const { answers } = yield* runScript("const number = 30_477;\nthrow Object.assign(new Error('Invalid value for set property'), { number });", rollBackOnThrow());
            assert.deepStrictEqual(Struct.pick(yield* takeFailure(answers), ['subject', 'number', 'reason']), { subject: 'Run const number = 30_477;: Invalid value for set property', number: Option.some(30_477), reason: { _tag: 'Thrown', line: Option.some(2) } });
        }),
    );

    it.effect(
        'refuses a body returning a promise without leaking its rejection',
        Effect.fnUntraced(function* () {
            const { answers, restored } = yield* runScript('return Promise.reject(new Error("rejected"));', runStep);
            assert.deepStrictEqual([(yield* takeFailure(answers)).reason, restored], [{ _tag: 'Invalid' }, true]);
        }),
    );

    it.effect(
        'answers a host module that fails to load as thrown at no line of the body, without running an undo step',
        Effect.fnUntraced(function* () {
            const { answers, steps, restored } = yield* runScript('return 7;', runStep, true);
            assert.deepStrictEqual([(yield* takeFailure(answers)).reason, steps, restored], [{ _tag: 'Thrown', line: Option.none() }, [], true]);
        }),
    );

    it.effect(
        'refuses, with no value, when the host returns before it ran the body',
        Effect.fnUntraced(function* () {
            const { answers } = yield* runScript('return 7;', Function.constVoid);
            assert.deepStrictEqual((yield* takeFailure(answers)).reason, { _tag: 'Thrown', line: Option.none() });
        }),
    );
});
