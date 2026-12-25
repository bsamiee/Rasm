import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { TuiKeymap } from '@rasm/tui/keymap';
import { playTui } from '@rasm/tui/testing/play-tui';
import { Cause, Effect, Schema } from 'effect';
import { Case, Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 30, height: 4, theme: { depth: 24 } } as const;

const Draft = OpenTui.component({ name: 'Draft', props: Schema.Struct({ label: Schema.String }), model: Schema.String, message: Schema.String }).make({
    init: () => '',
    update: (_, text) => text,
    subscriptions: ({ model }) => [TuiKeymap.subscribe([{ on: 'accept', message: `${model}!` }])],
    view: (h, text) =>
        h.box.style({ flexDirection: 'column' }).children(
            h.input
                .style({ width: 20 })
                .focused(true)
                .value(text)
                .on('input', ({ value }) => value),
            h.box
                .style({ width: 12, height: 1 })
                .on('mousedown', 'clicked')
                .children(h.text(`${h.props.label}:${text}`)),
        ),
});

const DraftCases = Case.make(Draft, { seeded: { props: { label: 'Note' }, messages: ['hello'] } });

// --- [TESTS] ---------------------------------------------------------------------------

describe('playTui', () => {
    it.effect(
        'plays a case whose key bindings answer',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* playTui(OpenTuiPlay.fromCase(DraftCases.seeded), STAGE);
            yield* root.expect(Locator.text('Note:hello')).toExist();
            yield* press('return');
            yield* root.expect(Locator.text('Note:hello!')).toExist();
        }),
    );

    it.effect.each(['', '<missing>'])(
        'refuses %j, which holds no key stroke',
        Effect.fnUntraced(function* (key) {
            const { press } = yield* playTui(OpenTuiPlay.make(Draft, { label: 'Note' }), STAGE);
            assert.isTrue(Cause.isIllegalArgumentError(yield* press(key).pipe(Effect.catchDefect(Effect.succeed))));
        }),
    );
});
