import { assert, describe, it } from '@effect/vitest';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { ExtendScript } from '@rasm/extendscript/script';
import { AlertSuppression } from '@rasm/illustrator/alert-suppression.es5';
import { runEcmaScript } from '@rasm/testing/adobe/run-ecmascript';
import { Effect } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('AlertSuppression', () => {
    it.effect(
        'hides alerts while a script runs and shows them again after it throws',
        Effect.fnUntraced(function* () {
            const envelope = ExtendScript.envelope({ host: '', polyfills: '', around: AlertSuppression.around });
            const { code } = yield* ExtendScript.lower(`${envelope.program('function () { throw application.app.userInteractionLevel; }')}\ntry { around(application, body, host); } catch (error) { error; }`, { filename: 'script.js' });
            const application = { app: { userInteractionLevel: 'interactive' }, UserInteractionLevel: { DONTDISPLAYALERTS: 'silent' } };
            assert.strictEqual(runEcmaScript(code, 3, { application, host: ExtendScriptHost }), 'silent');
            assert.strictEqual(application.app.userInteractionLevel, 'interactive');
        }),
    );
});
