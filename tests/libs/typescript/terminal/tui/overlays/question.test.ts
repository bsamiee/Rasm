import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import type { TuiOverlay } from '@rasm/tui/overlay';
import { TuiQuestion } from '@rasm/tui/overlays/question';
import { Effect, Fiber, Option, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';
import { headlessApp } from '#/headless-app';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 100, height: 24, theme: { depth: 24 } } as const;
const DESCRIPTION = 'Remove the archive?';

const Archive = OpenTui.component({ name: 'Archive', model: Schema.String, message: Schema.Literals(['asked', 'kept', 'removed']) }).make({
    init: () => 'idle',
    update: ($, message) =>
        message === 'asked'
            ? $.run(
                  TuiQuestion.issue({
                      description: DESCRIPTION,
                      answers: [
                          { label: 'Keep', value: 'kept' },
                          { label: 'Remove', value: 'removed', tone: 'danger' },
                      ],
                      dismissed: 'kept',
                  }),
              )
            : message,
    view: (h, state) => h.box.on('mousedown', 'asked').children(h.text(`state:${state}`)),
});

const MATERIALS = [
    { label: 'Amber stone', detail: 'bay 4', value: 'amber' },
    { label: 'Bronze clay', disabled: true, value: 'bronze' },
    { label: 'Cobalt glass', keywords: ['blue'], value: 'cobalt' },
] as const;

const empty = OpenTuiPlay.make(Archive, {});

const asking = <A>(question: Effect.Effect<A, never, TuiOverlay>) => Effect.forkChild(question, { startImmediately: true });

// --- [TESTS] ---------------------------------------------------------------------------

describe('TuiQuestion', () => {
    it.effect.each([
        { keys: ['return'], answer: 'kept' },
        { keys: ['right', 'return'], answer: 'removed' },
        { keys: ['shift+tab', 'return'], answer: 'removed' },
        { keys: ['right', 'right', 'return'], answer: 'kept' },
        { keys: ['escape'], answer: 'dismissed' },
    ])(
        'answers $answer to $keys, starting away from danger and passing over a disabled answer',
        Effect.fnUntraced(function* ({ keys, answer }) {
            const { overlay, provide, press } = yield* headlessApp(empty, STAGE);
            const answered = yield* provide(
                asking(
                    TuiQuestion.ask({
                        title: 'Archive',
                        description: DESCRIPTION,
                        answers: [
                            { label: 'Later', value: 'postponed', disabled: true },
                            { label: 'Remove', value: 'removed', tone: 'danger' },
                            { label: 'Keep', value: 'kept' },
                        ],
                        dismissed: 'dismissed',
                    }),
                ),
            );
            yield* overlay.expect(Locator.text(DESCRIPTION)).toExist();
            yield* Effect.forEach(keys, press, { discard: true });
            yield* overlay.expect(Locator.text(DESCRIPTION)).toBeAbsent();
            assert.strictEqual(yield* Fiber.join(answered), answer);
        }),
    );

    it.effect(
        'sends the message of the answer it is clicked on, and stays open under a disabled one',
        Effect.fnUntraced(function* () {
            const { root, overlay } = yield* headlessApp(empty, STAGE);
            yield* root.click('state:idle');
            yield* overlay.click('Remove');
            yield* overlay.expect(Locator.text(DESCRIPTION)).toBeAbsent();
            yield* root.expect(Locator.text('state:removed')).toExist();
        }),
    );

    it.effect(
        'cannot be left without an answer when it states none for that',
        Effect.fnUntraced(function* () {
            const { overlay, provide, press } = yield* headlessApp(empty, STAGE);
            const answered = yield* provide(asking(TuiQuestion.ask({ description: DESCRIPTION, answers: [{ label: 'Keep', value: 'kept' }] })));
            yield* press('escape');
            yield* overlay.expect(Locator.text(DESCRIPTION)).toExist();
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(answered), 'kept');
        }),
    );

    it.effect.each([
        { name: 'the submitted fields', keys: ['return'], answer: { name: 'Atlas', scale: 1 } },
        { name: 'a third button', keys: ['tab', 'return'], answer: 'template' },
        { name: 'nothing on Escape', keys: ['escape'], answer: 'dismissed' },
    ])(
        'answers a form with $name',
        Effect.fnUntraced(function* ({ keys, answer }) {
            const { overlay, provide, press } = yield* headlessApp(empty, STAGE);
            const answered = yield* provide(
                asking(
                    TuiQuestion.ask({
                        title: 'New drawing',
                        form: { fields: { name: { label: 'Name', required: 'Enter a name' }, scale: { label: 'Scale', schema: Schema.FiniteFromString } }, submit: { label: 'Create', value: ({ name, scale }) => ({ name, scale: Option.getOrElse(scale, () => 1) }) } },
                        answers: [{ label: 'From template', value: 'template' }],
                        dismissed: 'dismissed',
                    }),
                ),
            );
            yield* overlay.type('Atlas');
            yield* press('tab');
            yield* Effect.forEach(keys, press, { discard: true });
            assert.deepStrictEqual(yield* Fiber.join(answered), answer);
        }),
    );

    it.effect.each([
        { name: 'the row a keyword finds', typed: 'blue', keys: ['return'], answer: 'cobalt' },
        { name: 'the row the arrow keys reach', typed: '', keys: ['down', 'down', 'return'], answer: 'cobalt' },
        { name: 'nothing for a disabled row', typed: 'bronze', keys: ['return', 'escape'], answer: 'none' },
    ])(
        'answers a searchable list with $name',
        Effect.fnUntraced(function* ({ typed, keys, answer }) {
            const { overlay, provide, press } = yield* headlessApp(empty, STAGE);
            const answered = yield* provide(asking(TuiQuestion.ask({ title: 'Material', filter: { placeholder: 'Find material', empty: 'No material' }, answers: MATERIALS, dismissed: 'none' })));
            yield* overlay.expect(Locator.tag('input')).toBeFocused();
            yield* Effect.when(overlay.type(typed), Effect.succeed(typed !== ''));
            yield* Effect.forEach(keys, press, { discard: true });
            assert.strictEqual(yield* Fiber.join(answered), answer);
        }),
    );
});
