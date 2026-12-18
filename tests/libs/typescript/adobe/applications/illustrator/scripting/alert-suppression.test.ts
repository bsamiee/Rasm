import { assert, describe, it } from '@effect/vitest';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { ExtendScript } from '@rasm/extendscript/script';
import { AlertSuppression } from '@rasm/illustrator/scripting/alert-suppression.es5';
import { runEcmaScript } from '@rasm/testing/adobe/run-ecmascript';
import { Effect } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('AlertSuppression', () => {
    it.effect(
        'hides alerts while a script runs and shows them again after it throws',
        Effect.fnUntraced(function* () {
            const { code } = yield* ExtendScript.lower(`${ExtendScript.program('function () { throw application.app.userInteractionLevel; }', AlertSuppression.around)}\ntry { around(application, body, host); } catch (error) { error; }`, 'script.js');
            const application = { app: { userInteractionLevel: 'interactive' }, UserInteractionLevel: { DONTDISPLAYALERTS: 'silent' } };
            assert.strictEqual(runEcmaScript(code, 3, { application, host: ExtendScriptHost }), 'silent');
            assert.strictEqual(application.app.userInteractionLevel, 'interactive');
        }),
    );
});
