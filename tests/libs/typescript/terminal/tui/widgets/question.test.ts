import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { playTui } from '@rasm/tui/testing/play-tui';
import { TuiQuestion } from '@rasm/tui/widgets/question';
import { Effect, Schema } from 'effect';
import { Command } from 'effect/ui';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;
const BODY = 'Remove the archive?';

const Answer = Schema.Literals(['kept', 'removed', 'postponed', 'dismissed']);

const Removal = Schema.Struct({ tone: Schema.Literals(['danger', 'accent']) });

const AskRemoval = Command.make('test/tui/AskRemoval', { args: Removal }, ({ tone }) =>
    TuiQuestion.open({
        title: 'Archive',
        body: BODY,
        choices: [
            { label: 'Later', value: 'postponed' },
            { label: 'Keep', value: 'kept' },
            { label: 'Remove', value: 'removed', tone },
        ],
        dismissed: 'dismissed',
    }),
);

const Archive = OpenTui.component({ name: 'Archive', props: Removal, model: Schema.Null, message: Answer, events: Answer }).make({ init: ($) => $.set(null).run(AskRemoval.make($.props)), update: ($, answer) => $.emit(answer), view: (h) => h.text('Archive manager') });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Question', () => {
    it.effect.each([
        { tone: 'accent', keys: ['return'], answer: 'removed' },
        { tone: 'danger', keys: ['return'], answer: 'kept' },
        { tone: 'danger', keys: ['right', 'return'], answer: 'removed' },
        { tone: 'danger', keys: ['shift+tab', 'return'], answer: 'postponed' },
        { tone: 'danger', keys: ['tab', 'tab', 'return'], answer: 'postponed' },
        { tone: 'accent', keys: ['escape'], answer: 'dismissed' },
    ] as const)(
        'answers $answer to $keys where the last choice is of tone $tone',
        Effect.fnUntraced(function* ({ tone, keys, answer }) {
            const { root, overlay, press } = yield* playTui(OpenTuiPlay.make(Archive, { tone }), STAGE);
            yield* overlay.expect(Locator.text(BODY)).toExist();
            yield* Effect.forEach(keys, press, { discard: true });
            yield* overlay.expect(Locator.text(BODY)).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, [answer]);
        }),
    );

    it.effect(
        'answers with the choice it is clicked on',
        Effect.fnUntraced(function* () {
            const { root, overlay } = yield* playTui(OpenTuiPlay.make(Archive, { tone: 'danger' }), STAGE);
            yield* overlay.click(Locator.text('Later'));
            yield* overlay.expect(Locator.text(BODY)).toBeAbsent();
            assert.deepStrictEqual(root.root.emitted, ['postponed']);
        }),
    );
});
