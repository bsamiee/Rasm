import { AcrobatScript } from '@rasm/acrobat/script.node';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { acrobat } from '@rasm/testing-adobe/contracts/acrobat';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Context, Effect, Layer, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const TITLE = 'Lot schedule';
const decode = ExtendScript.decode(Schema.Struct({ result: Schema.Json }), 'Acrobat double');

class Scripts extends Context.Service<Scripts>()('@rasm/test-acrobat/contract.test/Scripts', {
    make: Effect.gen(function* () {
        const bundle = (entry: string, name: string) => Effect.promise(() => bundleScript.call({ id: import.meta.filename }, entry, name));
        const { engine, program, wrap } = AcrobatScript.envelope(yield* Effect.all({ host: bundle('@rasm/extendscript/host.es5', 'host'), dialogs: bundle('@rasm/acrobat/suppress-dialogs.es5', 'dialogs') }, { concurrency: 'unbounded' }));
        const document = { dirty: true, info: { Title: TITLE }, path: '/lots.pdf', getField: (name: string) => ({ name, type: 'text' }), closeDoc: () => undefined };
        const app = { alert: () => 'shown', activeDocs: [document] };
        return {
            run: Effect.fnUntraced(function* (code: string) {
                const { code: lowered } = yield* ExtendScript.lower(program(code), { filename: 'program.ts', engine });
                const reply = yield* Schema.decodeUnknownEffect(Schema.String)(runEcmaScript(wrap(lowered), 5, { app, event: {}, security: {}, spell: {}, util: {}, Report: {} }));
                return Option.some((yield* decode(reply)).result);
            }),
        };
    }),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

acrobat.onDouble(Layer.effect(Scripts, Scripts.make), { execute: (code) => Scripts.use(({ run }) => run(code)), state: Effect.succeed({ title: TITLE }) });
