import { assert, layer } from '@effect/vitest';
import { AcrobatScript } from '@rasm/acrobat/script.node';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { ObjectModelError } from '@rasm/object-model/errors';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Context, Effect, Layer, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

class Acrobat extends Context.Service<Acrobat>()('@rasm/test-acrobat/script.test/Acrobat', {
    make: Effect.map(
        Effect.promise(() => Promise.all([bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), bundleScript.call({ id: import.meta.filename }, '@rasm/acrobat/suppress-dialogs.es5', 'dialogs')])),
        ([host, dialogs]) => {
            const { engine, program, wrap } = AcrobatScript.envelope({ host, dialogs });
            return {
                complete: Effect.fnUntraced(function* (body: string) {
                    const { code } = yield* ExtendScript.lower(program(body), { filename: 'program.ts', engine });
                    const reply = runEcmaScript(wrap(code), 5, { app: { alert: () => 'shown', execMenuItem: () => 'shown' }, event: {}, security: {}, spell: {}, util: {}, Report: {}, documentFileName: 'spec.pdf' });
                    return yield* Schema.decodeUnknownEffect(Schema.String)(reply).pipe(Effect.flatMap(ExtendScript.decode(Schema.Struct({ result: Schema.Json }), 'program')));
                }),
            };
        },
    ),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Acrobat, Acrobat.make))('AcrobatScript', (it) => {
    it.effect(
        'answers the value of a program reading its document, its alerts dismissed',
        Effect.fnUntraced(function* () {
            const { complete } = yield* Acrobat;
            assert.deepStrictEqual(yield* complete('function () { return { name: this.documentFileName, answered: app.alert("Save?", 0, 2) }; }'), { result: { name: 'spec.pdf', answered: 3 } });
        }),
    );

    it.effect.each([
        { outcome: 'a call that opens a dialog', program: 'function () { return app.execMenuItem("SaveAs"); }', reason: 'Invalid' },
        { outcome: 'an error thrown with no line', program: 'function () { throw new Error("no such field"); }', reason: 'Refused' },
        { outcome: 'an error thrown at a line', program: 'function () { throw { message: "no such field", lineNumber: 4 }; }', reason: 'Thrown' },
    ])(
        'fails with $reason for $outcome',
        Effect.fnUntraced(function* ({ program, reason }) {
            const { complete } = yield* Acrobat;
            const failed = yield* Effect.flip(complete(program));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, reason);
        }),
    );
});
