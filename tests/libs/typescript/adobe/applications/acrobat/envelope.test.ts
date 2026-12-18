import { assert, it } from '@effect/vitest';
import { AcrobatEnvelope } from '@rasm/acrobat/envelope';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { ScriptVm } from '@rasm/testing/adobe/script-vm';
import { Cause, Effect } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'AcrobatEnvelope wraps program, host, and suppressDialogs in ES5 VM returning Completion.UriComponent',
    Effect.fnUntraced(function* () {
        const [host, dialogs] = yield* Effect.all([
            Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'), catch: (cause) => new Cause.UnknownError(cause, 'host bundle') }),
            Effect.tryPromise({ try: () => bundleScript.call({ id: import.meta.filename }, '@rasm/acrobat/suppress-dialogs.es5', 'dialogs'), catch: (cause) => new Cause.UnknownError(cause, 'dialog bundle') }),
        ]);
        const sandbox = {
            app: {
                alert: () => {
                    throw new Error('real alert must not run');
                },
                execMenuItem: () => {
                    throw new Error('real execMenuItem must not run');
                },
            },
            event: {},
            security: {},
            spell: {},
            util: {},
            Report: {},
            docName: 'spec.pdf',
        };

        const lowered = yield* ExtendScript.lower(AcrobatEnvelope.program('function () { return { alert: app.alert("hi", 0, 2), name: this.docName }; }'), 'body.ts', { targets: AcrobatEnvelope.engine });
        const okScript = AcrobatEnvelope.wrap(lowered.code, host, dialogs);
        const okDecoded = yield* ScriptVm.decode(okScript, Completion.UriComponent, { sandbox, es5: true });
        assert.deepStrictEqual(okDecoded.result, { _tag: 'Value', value: { result: { alert: 3, name: 'spec.pdf' } } });

        const refused = yield* ExtendScript.lower(AcrobatEnvelope.program('function () { return app.execMenuItem("SaveAs"); }'), 'refused.ts', { targets: AcrobatEnvelope.engine });
        const refusedScript = AcrobatEnvelope.wrap(refused.code, host, dialogs);
        const refusedDecoded = yield* ScriptVm.decode(refusedScript, Completion.UriComponent, { sandbox, es5: true });
        assert.deepStrictEqual(refusedDecoded.result, { _tag: 'IllegalArgument', message: 'execMenuItem SaveAs opens a dialog' });
    }),
);
