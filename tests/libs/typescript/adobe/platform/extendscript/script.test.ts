import { runInNewContext } from 'node:vm';
import { assert, describe, it } from '@effect/vitest';
import { ExtendScript } from '@rasm/extendscript/script';
import { ObjectModelError } from '@rasm/object-model/errors';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Effect, Option, Schema, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(ExtendScript, () => {
    it.effect(
        'runs a TypeScript body under the wrapper it was given, as one script an engine without ES5 built-ins answers',
        Effect.fnUntraced(function* () {
            const app = { level: 'interactive' };
            const engine = new ExtendScript({ runBody: ({ app: target }: { readonly app: object }, body, runtime) => runtime.preserve(target, { level: 'silent' }, body) });
            const script = yield* engine.compile('const seen: string = app.level;\nreturn { seen, squares: [1, 2, 3].map((n) => n ** 2), inks: Object.keys({ " cyan ": 1, spot: 2 }).filter((name) => name !== "spot").map((name) => name.trim()) };');
            assert.deepStrictEqual(yield* script.decode(Schema.Json)(runEcmaScript(script.source.text, 3, { app })), Option.some({ seen: 'silent', squares: [1, 4, 9], inks: ['cyan'] }));
            assert.strictEqual(app.level, 'interactive');
        }),
    );

    it.effect.each<{ readonly expression: string; readonly expected: Pick<ObjectModelError, 'reason' | 'subject' | 'number'> }>([
        { expression: '{ message: "No such element", number: 1302, line: sent }', expected: { reason: { _tag: 'Thrown', line: Option.some(2) }, subject: 'Run const index = 9;: No such element', number: Option.some(1302) } },
        { expression: 'new Error("no such field")', expected: { reason: { _tag: 'Thrown', line: Option.none() }, subject: 'Run const index = 9;: no such field', number: Option.none() } },
        { expression: '{ _tag: "IllegalArgument", message: "Expected Unit" }', expected: { reason: { _tag: 'Invalid' }, subject: 'Expected Unit', number: Option.none() } },
    ])(
        'fails with $expected.reason where line 2 of a body throws $expression',
        Effect.fnUntraced(function* ({ expression, expected }) {
            const script = yield* new ExtendScript().compile(`const index = 9;\nthrow ${expression};`);
            const sent = script.source.text.split('\n').findIndex((line) => line.trim().startsWith('throw ')) + 1;
            const failure = yield* Effect.flip(script.decode(Schema.Json)(runInNewContext(script.source.text, { sent })));
            assert.instanceOf(failure, ObjectModelError);
            assert.deepStrictEqual(Struct.pick(failure, ['reason', 'subject', 'number']), expected);
        }),
    );
});
