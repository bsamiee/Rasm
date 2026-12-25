import { runInNewContext } from 'node:vm';
import { assert, describe, it } from '@effect/vitest';
import { AcrobatProduct } from '@rasm/acrobat/product.node';
import { acrobatContract } from '@rasm/testing-adobe/contracts/acrobat';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Array, Effect, Layer, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const HOST = {
    app: { alert: () => 'shown', execMenuItem: () => 'shown' },
    documentFileName: 'spec.pdf',
    getField: (name: string) => {
        throw Object.assign(new Error(`no field ${name}`), { stack: undefined });
    },
    visit: (callback: () => unknown) => callback(),
};

const TITLE = 'Lot schedule';
const DOCUMENT = {
    dirty: true,
    info: { Title: TITLE },
    path: '/lots.pdf',
    getPageBox: () => {
        throw new TypeError('Invalid argument type.');
    },
    getField: (name: string) => ({ name, type: 'text' }),
    closeDoc: () => undefined,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const complete = Effect.fnUntraced(function* (body: string, host: object = HOST) {
    const script = yield* AcrobatProduct.script.compiler.compile(body);
    return yield* script.decode(Schema.Json)(runEcmaScript(script.source.text, 5, host));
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

    it.effect.each([
        { failure: 'its own throw', body: 'const lot = 7;\n\nthrow new Error("no lot");', message: 'no lot: thrown (3)' },
        { failure: 'an error of Acrobat with no stack', body: 'const lot = 7;\nconst read = () =>\n    getField("Lot");\nreturn read();', message: 'no field Lot: thrown (3)' },
        { failure: 'an error thrown in a file of its own', body: 'const lot = 7;\nreturn this.visit(null);', message: 'callback is not a function: thrown (2)' },
        { failure: 'a throw inside a callback Acrobat calls', body: 'const lot = 7;\nreturn this.visit(() => {\n    const site = 2;\n    throw new Error("no site");\n});', message: 'no site: thrown (4)' },
    ])(
        'names the line of $failure, whatever number the engine gives the first line of a script',
        Effect.fnUntraced(function* ({ body, message }) {
            const script = yield* AcrobatProduct.script.compiler.compile(body);
            const failures = yield* Effect.forEach([0, 6], (lineOffset) => Effect.flip(script.decode(Schema.Json)(runInNewContext(script.source.text, HOST, { lineOffset }))));
            assert.deepStrictEqual(Array.dedupe(failures.map((failed) => failed.message)), [`Run const lot = 7;: ${message}`]);
        }),
    );
});

// --- [CONTRACT]

acrobatContract.onFake(Layer.empty, { execute: (code) => complete(`return (${code}).call(this);`, { ...DOCUMENT, app: { alert: () => 'shown', activeDocs: [DOCUMENT] } }), state: Effect.succeed({ title: TITLE }) });
