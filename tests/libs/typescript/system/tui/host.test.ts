import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { TuiError } from '@rasm/tui/errors';
import { TuiHost } from '@rasm/tui/host';
import { Effect, ErrorReporter, Schema } from 'effect';
import { TerminalCapabilities } from 'effect/cli';

// --- [MODELS] --------------------------------------------------------------------------

const Input = OpenTui.component({ name: 'Editor', model: Schema.String, message: Schema.String }).make({
    init: () => '',
    update: (_, text) => text,
    view: (h, text) =>
        h.input
            .style({ width: 12 })
            .focused(true)
            .value(text)
            .on('input', ({ value }) => value),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui TuiHost', () => {
    it.effect(
        'refuses a non-interactive terminal before opening a renderer, even when color is available',
        Effect.fnUntraced(function* () {
            const failure = yield* TuiHost.run(Input, {}).pipe(Effect.provideService(TerminalCapabilities.TerminalCapabilities, { canColor: true, canAnimate: false, canPrompt: false }), Effect.flip);
            assert.instanceOf(failure, TuiError);
            assert.deepStrictEqual(failure.reason, { _tag: 'NotInteractive' });
            assert.strictEqual(failure.subject, 'terminal');
            assert.strictEqual(failure[ErrorReporter.severity], 'Warn');
        }),
    );
});
