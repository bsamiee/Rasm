import { assert, layer } from '@effect/vitest';
import { AcrobatEnvelope } from '@rasm/acrobat/envelope';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { runEcmaScript } from '@rasm/testing/adobe/run-ecmascript';
import { Context, Effect, Layer, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

class Acrobat extends Context.Service<Acrobat>()('@rasm/test-acrobat/envelope.test/Acrobat', {
    make: Effect.map(
        Effect.promise(() => Promise.all([bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), bundleScript.call({ id: import.meta.filename }, '@rasm/acrobat/suppress-dialogs.es5', 'dialogs')])),
        ([host, dialogs]) => ({
            complete: Effect.fnUntraced(function* (program: string) {
                const { code } = yield* ExtendScript.lower(AcrobatEnvelope.program(program), 'program.ts', { targets: AcrobatEnvelope.engine });
                const reply = runEcmaScript(AcrobatEnvelope.wrap(code, host, dialogs), 5, { app: { alert: () => 'shown', execMenuItem: () => 'shown' }, event: {}, security: {}, spell: {}, util: {}, Report: {}, documentFileName: 'spec.pdf' });
                return yield* Schema.decodeUnknownEffect(Completion.UriComponent)(reply);
            }),
        }),
    ),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Acrobat, Acrobat.make))('AcrobatEnvelope', (it) => {
    it.effect.each([
        { outcome: 'the value of a program reading its document', program: 'function () { return { name: this.documentFileName, answered: app.alert("Save?", 0, 2) }; }', completion: { _tag: 'Value', value: { result: { name: 'spec.pdf', answered: 3 } } } },
        { outcome: 'the refusal of a call that opens a dialog', program: 'function () { return app.execMenuItem("SaveAs"); }', completion: { _tag: 'IllegalArgument' } },
        { outcome: 'the error a program throws', program: 'function () { throw new Error("no such field"); }', completion: { _tag: 'Thrown', message: 'no such field' } },
    ])(
        'completes with $outcome',
        Effect.fnUntraced(function* ({ program, completion }) {
            const { complete } = yield* Acrobat;
            assert.containSubset(yield* complete(program), completion);
        }),
    );
});
