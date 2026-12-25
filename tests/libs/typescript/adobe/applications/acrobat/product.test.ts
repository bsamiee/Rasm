import { assert, describe, it } from '@effect/vitest';
import { AcrobatProduct } from '@rasm/acrobat/product.node';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Effect, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const HOST = { app: { alert: () => 'shown', execMenuItem: () => 'shown' }, event: {}, security: {}, spell: {}, util: {}, Report: {}, documentFileName: 'spec.pdf' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const complete = Effect.fnUntraced(function* (body: string) {
    const script = yield* AcrobatProduct.script.engine.compile(body);
    return yield* script.decode(Schema.Json)(runEcmaScript(script.source.text, 5, HOST));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('AcrobatProduct', () => {
    it.effect(
        'answers the value of a body reading its document, its alerts dismissed',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* complete('return { name: this.documentFileName, answered: app.alert("Save?", 0, 2) };'), Option.some({ name: 'spec.pdf', answered: 3 }));
        }),
    );

    it.effect(
        'refuses a call that opens a dialog, naming the call',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(complete('return app.execMenuItem("SaveAs");'));
            assert.strictEqual(failed.message, 'execMenuItem SaveAs opens a dialog: invalid');
        }),
    );

    it.effect(
        'names the body line of a throw, as Acrobat counts the first line of a script as 0',
        Effect.fnUntraced(function* () {
            const script = yield* AcrobatProduct.script.engine.compile('const lot = 7;\nthrow { message: "no such field", lineNumber: sent };');
            const sent = script.source.text.split('\n').findIndex((line) => line.trim().startsWith('throw '));
            const failed = yield* Effect.flip(script.decode(Schema.Json)(runEcmaScript(script.source.text, 5, { ...HOST, sent })));
            assert.strictEqual(failed.message, 'Run const lot = 7;: no such field: thrown (2)');
        }),
    );
});
