import { assert, describe, it } from '@effect/vitest';
import { ExtendScript } from '@rasm/extendscript/script';
import { AlertSuppression } from '@rasm/illustrator/alert-suppression.es5';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Effect, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('AlertSuppression', () => {
    it.effect(
        'hides alerts while a script runs and shows them again after it throws',
        Effect.fnUntraced(function* () {
            const app = { userInteractionLevel: 'interactive' };
            const script = yield* new ExtendScript(AlertSuppression).compile('throw { message: app.userInteractionLevel };');
            const failed = yield* Effect.flip(script.decode(Schema.Json)(runEcmaScript(script.source.text, 3, { app, UserInteractionLevel: { DONTDISPLAYALERTS: 'silent' } })));
            assert.deepStrictEqual([failed.message, app.userInteractionLevel], ['Run throw { message: app.userInteractionLevel };: silent: thrown', 'interactive']);
        }),
    );
});
