import { OpenTui } from '@effect/ui-opentui';
import { OpenTuiPlay } from '@effect/ui-opentui/testing';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { MouseButtons } from '@opentui/core/testing';
import { TuiError } from '@rasm/tui/errors';
import { TuiOverlay } from '@rasm/tui/overlay';
import { TuiQuestion } from '@rasm/tui/overlays/question';
import { Array, Cause, Effect, Exit, Fiber, Option, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';
import { TestApp } from '#/test-app';

// --- [FIXTURES] ------------------------------------------------------------------------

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

const askInBackground = <A>(question: Effect.Effect<A, never, TuiOverlay>) => Effect.forkChild(question, { startImmediately: true });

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
            const { overlay, provide, press } = yield* TestApp.headless(empty);
            const answerFiber = yield* provide(
                askInBackground(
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
            assert.strictEqual(yield* Fiber.join(answerFiber), answer);
        }),
    );

    it.effect(
        'sends the message of the answer it is clicked on, and stays open under a disabled one',
        Effect.fnUntraced(function* () {
            const { root, overlay } = yield* TestApp.headless(empty);
            yield* root.click('state:idle');
            yield* overlay.click('Remove');
            yield* overlay.expect(Locator.text(DESCRIPTION)).toBeAbsent();
            yield* root.expect(Locator.text('state:removed')).toExist();
        }),
    );

    it.effect(
        'cannot be left without an answer when it states none for that',
        Effect.fnUntraced(function* () {
            const { overlay, provide, press } = yield* TestApp.headless(empty);
            const answerFiber = yield* provide(askInBackground(TuiQuestion.ask({ description: DESCRIPTION, answers: [{ label: 'Keep', value: 'kept' }] })));
            yield* press('escape');
            yield* overlay.expect(Locator.text(DESCRIPTION)).toExist();
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(answerFiber), 'kept');
        }),
    );

    it.effect.each([
        { name: 'the submitted fields and those it starts from', keys: ['return'], answer: { name: 'Atlas', scale: 2 } },
        { name: 'a third button', keys: ['tab', 'return'], answer: 'template' },
        { name: 'nothing on Escape', keys: ['escape'], answer: 'dismissed' },
    ])(
        'answers a form with $name',
        Effect.fnUntraced(function* ({ keys, answer }) {
            const { overlay, provide, press } = yield* TestApp.headless(empty);
            const answerFiber = yield* provide(
                askInBackground(
                    TuiQuestion.ask({
                        title: 'New drawing',
                        form: { fields: { name: { label: 'Name', required: 'Enter a name' }, scale: { label: 'Scale', schema: Schema.FiniteFromString } }, initial: { scale: '2' }, submit: { label: 'Create', value: ({ name, scale }) => ({ name, scale: Option.getOrElse(scale, () => 1) }) } },
                        answers: [{ label: 'From template', value: 'template' }],
                        dismissed: 'dismissed',
                    }),
                ),
            );
            yield* overlay.type('Atlas');
            yield* press('tab');
            yield* Effect.forEach(keys, press, { discard: true });
            assert.deepStrictEqual(yield* Fiber.join(answerFiber), answer);
        }),
    );

    it.effect.each([
        { name: 'the row a keyword finds', query: 'blue', keys: ['return'], answer: 'cobalt' },
        { name: 'the row the arrow keys reach', query: '', keys: ['down', 'down', 'return'], answer: 'cobalt' },
        { name: 'nothing for a disabled row', query: 'bronze', keys: ['return', 'escape'], answer: 'none' },
        { name: 'the row it starts on', query: '', keys: ['return'], focus: 2, answer: 'cobalt' },
    ])(
        'answers a searchable list with $name',
        Effect.fnUntraced(function* ({ query, keys, focus, answer }) {
            const { overlay, provide, press } = yield* TestApp.headless(empty);
            const answerFiber = yield* provide(askInBackground(TuiQuestion.ask({ title: 'Material', filter: { placeholder: 'Find material', empty: 'No material' }, answers: MATERIALS, focus, dismissed: 'none' })));
            yield* overlay.expect(Locator.tag('input')).toBeFocused();
            yield* Effect.when(overlay.type(query), Effect.succeed(query !== ''));
            yield* Effect.forEach(keys, press, { discard: true });
            assert.strictEqual(yield* Fiber.join(answerFiber), answer);
        }),
    );

    it.live.each([
        { width: 80, height: 24, theme: { depth: 24 } },
        { width: 60, height: 16, theme: { depth: 8 } },
        { width: 40, height: 16, theme: { depth: 4 } },
        { width: 24, height: 12, theme: {} },
    ] as const)(
        'draws its whole text and every answer inside its frame, with one line between them, on $width by $height cells',
        Effect.fnUntraced(function* ({ width, ...stage }) {
            const { rows, provide } = yield* TestApp.rendered(Archive, {}, { width, ...stage });
            const answers = ['Save as a draft', 'Discard changes', 'Keep editing'];
            yield* provide(askInBackground(TuiQuestion.ask({ title: 'Close without saving the archive?', description: 'Type the name of the archive to continue. LAST WORDS', answers: answers.map((label) => ({ label, value: label })) })));
            const currentRows = yield* rows;
            const text = currentRows.join(' ').replaceAll(/[\s│┃]+/gv, ' ');
            assert.deepStrictEqual(
                ['LAST WORDS', ...answers].filter((part) => !text.includes(part)),
                [],
            );
            assert.deepStrictEqual(
                currentRows.filter((row) => row.length > width || (/[│┃]/v.test(row) && !/^ *[│┃].*[│┃]$/v.test(row))),
                [],
            );
            assert.strictEqual(currentRows.filter((row) => /^ *[│┃] *[│┃]$/v.test(row)).length, 1);
        }),
    );

    it.live(
        'fits a long list to the terminal, border and last row included, through a resize to nothing and back',
        Effect.fnUntraced(function* () {
            const { rows, press, act, setup, provide } = yield* TestApp.rendered(Archive, {}, { width: 40, height: 12, theme: { depth: 24, aspect: 1 } });
            const answers = Array.makeBy(40, (index) => ({ label: `Row ${index.toString().padStart(2, '0')}`, value: index }));
            yield* provide(askInBackground(TuiQuestion.ask({ title: 'Bay', filter: {}, answers })));
            const borders = Effect.map(rows, (currentRows) => ['┌', '┐', '└', '┘'].map((corner) => currentRows.flatMap((row, y) => Array.filter([[row.indexOf(corner), y]], ([x = -1]) => x >= 0))));
            const corners = [[[1, 1]], [[38, 1]], [[1, 10]], [[38, 10]]];
            assert.deepStrictEqual(yield* borders, corners);
            yield* press('ctrl+end');
            assert.include((yield* rows).join(' '), 'Row 39');
            yield* act(() => setup.resize(1, 1));
            yield* act(() => setup.resize(40, 12));
            assert.deepStrictEqual(yield* borders, corners);
            assert.include((yield* rows).join(' '), 'Row 39');
        }),
    );

    it.live.each([
        { name: 'in a row', layout: 'row' },
        { name: 'in a list', layout: 'list' },
    ] as const)(
        'reaches the last of thirty answers $name, drawn before it is given',
        Effect.fnUntraced(function* ({ layout }) {
            const { frame, press, provide } = yield* TestApp.rendered(Archive, {}, { width: 60, height: 12 });
            const answers = Array.makeBy(30, (index) => ({ label: `Bay ${index}`, detail: `${index} crates`, value: index }));
            const answerFiber = yield* provide(askInBackground(TuiQuestion.ask({ title: 'Bay', layout, answers })));
            yield* frame;
            yield* press(layout === 'list' ? 'j end' : 'shift+tab');
            const currentFrame = yield* frame;
            assert.include(currentFrame, 'Bay 29');
            assert.strictEqual(currentFrame.includes('29 crates'), layout === 'list');
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(answerFiber), 29);
        }),
    );

    it.live(
        'takes one click of the main button on an answer or a row, and no other press',
        Effect.fnUntraced(function* () {
            const { click, find, act, setup, provide, frame } = yield* TestApp.rendered(Archive, {});
            const buttons = yield* provide(
                askInBackground(
                    TuiQuestion.ask({
                        answers: [
                            { label: 'Keep', value: 'kept' },
                            { label: 'Remove', value: 'removed', disabled: true },
                        ],
                    }),
                ),
            );
            yield* click('Remove');
            yield* click('Keep', MouseButtons.RIGHT);
            const [from] = yield* find('Remove');
            const [to] = yield* find('Keep');
            assertTrue(from !== undefined && to !== undefined);
            yield* act(() => setup.mockMouse.drag(from.x, from.y, to.x, to.y));
            assert.include(yield* frame, 'Keep');
            yield* click('Keep');
            assert.strictEqual(yield* Fiber.join(buttons), 'kept');
            const listAnswer = yield* provide(askInBackground(TuiQuestion.ask({ filter: {}, answers: MATERIALS })));
            yield* click('Bronze clay');
            yield* click('Cobalt glass');
            assert.strictEqual(yield* Fiber.join(listAnswer), 'cobalt');
        }),
    );

    it.live.each([
        { name: 'keeps what was typed into a form', form: true, pointer: undefined, left: false },
        { name: 'leaves a form that allows it', form: true, pointer: false, left: true },
        { name: 'leaves a question without a form', form: false, pointer: undefined, left: true },
        { name: 'keeps a question that refuses it', form: false, pointer: true, left: false },
    ])(
        '$name on a click outside it, and leaves on Escape',
        Effect.fnUntraced(function* ({ form, pointer, left }) {
            const { act, setup, press, type, frame, provide } = yield* TestApp.rendered(Archive, {});
            const answerFiber = yield* provide(
                askInBackground(TuiQuestion.ask({ disablePointerDismissal: pointer, dismissed: 'left', ...(form ? { form: { fields: { name: { label: 'Name' } }, submit: { label: 'Create', value: () => 'created' } } } : { description: 'Atlas', answers: [{ label: 'Create', value: 'created' }] }) })),
            );
            yield* frame;
            yield* Effect.when(type('Atlas'), Effect.succeed(form));
            yield* act(() => setup.mockMouse.click(0, 20));
            assert.strictEqual((yield* frame).includes('Atlas'), !left);
            yield* press('escape');
            assert.strictEqual(yield* Fiber.join(answerFiber), 'left');
        }),
    );

    it.effect(
        'dies with the question where no answer can be given',
        Effect.fnUntraced(function* () {
            const { provide } = yield* TestApp.headless(empty);
            const exit = yield* provide(Effect.exit(TuiQuestion.ask({ title: 'Locked', answers: [{ label: 'Keep', value: 'kept', disabled: true }] })));
            assertTrue(Exit.isFailure(exit));
            const failure = Cause.squash(exit.cause);
            assert.instanceOf(failure, TuiError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Unanswerable' }, 'Locked']);
        }),
    );

    it.live(
        'asks one question of the page at a time in the order they came, and a question about leaving one over it',
        Effect.fnUntraced(function* () {
            const { frame, press, provide } = yield* TestApp.rendered(Archive, {});
            const ask = (title: string) => TuiQuestion.ask({ title, answers: [{ label: 'Go on', value: title }] });
            const leaving = yield* provide(askInBackground(TuiOverlay.use(({ open }) => open({ content: Archive, props: {}, resolve: Option.none<string>, close: () => Effect.asSome(ask('Leave the draft?')) }))));
            const waiting = yield* provide(askInBackground(ask('Update now?')));
            const last = yield* provide(askInBackground(ask('Rate this?')));
            const titles = Effect.map(frame, (currentFrame) => ['Leave the draft?', 'Update now?', 'Rate this?'].filter((title) => currentFrame.includes(title)));
            assert.deepStrictEqual(yield* titles, []);
            yield* press('escape');
            assert.deepStrictEqual(yield* titles, ['Leave the draft?']);
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(leaving), 'Leave the draft?');
            assert.deepStrictEqual(yield* titles, ['Update now?']);
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(waiting), 'Update now?');
            assert.deepStrictEqual(yield* titles, ['Rate this?']);
            yield* press('return');
            assert.strictEqual(yield* Fiber.join(last), 'Rate this?');
        }),
    );
});
