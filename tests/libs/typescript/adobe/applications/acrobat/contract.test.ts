import { AcrobatProduct } from '@rasm/acrobat/product.node';
import { acrobatContract } from '@rasm/testing-adobe/contracts/acrobat';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Effect, Layer, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const TITLE = 'Lot schedule';
const DOCUMENT = { dirty: true, info: { Title: TITLE }, path: '/lots.pdf', getField: (name: string) => ({ name, type: 'text' }), closeDoc: () => undefined };

// --- [TESTS] ---------------------------------------------------------------------------

acrobatContract.onFake(Layer.empty, {
    execute: Effect.fnUntraced(function* (code) {
        const script = yield* AcrobatProduct.script.engine.compile(`return (${code}).call(this);`);
        return yield* script.decode(Schema.Json)(runEcmaScript(script.source.text, 5, { app: { alert: () => 'shown', activeDocs: [DOCUMENT] }, event: {}, security: {}, spell: {}, util: {}, Report: {} }));
    }),
    state: Effect.succeed({ title: TITLE }),
});
