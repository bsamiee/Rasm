import { assert, describe, it } from '@effect/vitest';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { AlertSuppression } from '@rasm/illustrator/scripting/alert-suppression.es5';
import { ScriptVm } from '@rasm/testing/adobe/script-vm';
import { Effect, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('ExtendScript alert suppression', () => {
    it.effect(
        'suppresses alerts only while its body runs, and after the body throws',
        Effect.fnUntraced(function* () {
            const source = `
            var target = { app: { userInteractionLevel: "interactive" }, UserInteractionLevel: { DONTDISPLAYALERTS: "silent" } };
            var during, outcome;
            try {
                (${AlertSuppression.around})(target, function () {
                    during = target.app.userInteractionLevel;
                    throw new Error("body failed");
                }, host);
            } catch (error) { outcome = error.message; }
            ({ during: during, outcome: outcome, after: target.app.userInteractionLevel });
        `;
            const { result } = yield* ScriptVm.decode(source, Schema.Struct({ during: Schema.String, outcome: Schema.String, after: Schema.String }), { sandbox: { host: ExtendScriptHost }, es5: true });
            assert.deepStrictEqual(result, { during: 'silent', outcome: 'body failed', after: 'interactive' });
        }),
    );
});
