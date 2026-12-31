import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Localized } from '@rasm/web-ui/localized';
import { Overlay } from '@rasm/web-ui/overlay';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { Question } from '@rasm/web-ui/overlays/question';
import { Deferred, Effect, Fiber, Layer, Logger, Queue, Schema, Semaphore } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ RequestedDeletion: {}, Deleted: {}, Kept: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const deletion = { title: 'Delete sheet?', description: 'This cannot be undone' };

const deletionAnswers = [
    { label: 'Keep', value: 'kept' },
    { label: 'Delete', tone: 'danger', value: 'deleted' },
] as const;

const Sheets = Html.component({ name: 'Sheets', props: Schema.Struct({ editing: Schema.Boolean }), model: Schema.String, message: Message, reads: Localized.reads }).make({
    init: () => 'nothing',
    update: { RequestedDeletion: ($) => $.set('asking').run(Question.command({ ...deletion, answers: [{ label: 'Keep' }, { label: 'Delete', tone: 'danger', value: Message.Deleted() }] })), Deleted: () => 'deleted', Kept: () => 'kept' },
    view: (h, state) =>
        h.main.children(
            h.output.attr('aria-label', 'State').children(state),
            h.button.attr('type', 'button').on('click', Message.RequestedDeletion()).children('Delete'),
            Question(h, {
                key: 'inline',
                title: 'Run the tests?',
                answers: [
                    { label: 'Skip', value: false },
                    { label: 'Run', effect: Effect.succeed(true) },
                ],
                onAnswer: (isConfirmed) => (isConfirmed ? Message.Deleted() : Message.Kept()),
            }),
            OverlayDialog(h, { key: 'editor', title: 'Editor', open: h.props.editing, children: () => h.p('A draft') }),
            Overlay(h, {}),
        ),
});

const services = Question.layer.pipe(Layer.provideMerge(AtomRegistry.layer));

const mountPage = Effect.fnUntraced(function* (editing = false) {
    const container = yield* attachElement('div');
    yield* BrowserHost.mountEffect(Sheets, { editing }, container, { head: false });
    return container;
});

const click = (name: string, role: 'alertdialog' | 'dialog' = 'alertdialog') => Effect.promise(() => page.getByRole(role).getByRole('button', { name, exact: true }).click());

const expectAbsent = (name: string, role: 'alertdialog' | 'dialog' = 'alertdialog') => Effect.promise(() => expect.element(page.getByRole(role, { name })).not.toBeInTheDocument());
const expectVisible = (name: string, role: 'alertdialog' | 'dialog' = 'alertdialog') => Effect.promise(() => expect.element(page.getByRole(role, { name })).toBeVisible());

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'waits for an answer with the harmless one in focus, hands it back, and returns focus to where the person was',
    Effect.fnUntraced(function* () {
        const container = yield* mountPage();
        yield* Effect.sync(() => container.querySelector('button')?.focus());
        const answer = yield* Effect.forkChild(Question.ask({ ...deletion, answers: deletionAnswers }));
        yield* expectVisible('Delete sheet?');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Keep' })).toHaveFocus());
        const findings = yield* Effect.promise(() => scanAccessibility(container));
        assert.deepStrictEqual(
            findings.filter(({ rule, outcome }) => rule !== 'aria-hidden-focus' || outcome !== 'incomplete'),
            [],
        );
        yield* click('Delete');
        assert.strictEqual(yield* Fiber.join(answer), 'deleted');
        yield* expectAbsent('Delete sheet?');
        yield* Effect.promise(() => expect.poll(() => document.activeElement).toBe(container.querySelector('button')));
    }, Effect.provide(services)),
);

it.live(
    'tells a dismissal from an answer: refused by default, the caller’s own value where one stands for it',
    Effect.fnUntraced(function* () {
        yield* mountPage();
        const failedAnswer = yield* Effect.forkChild(Effect.flip(Question.ask({ ...deletion, answers: deletionAnswers })));
        yield* expectVisible('Delete sheet?');
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        assert.strictEqual((yield* Fiber.join(failedAnswer)).reason._tag, 'Rejected');
        yield* expectAbsent('Delete sheet?');
        const dismissedAnswer = yield* Effect.forkChild(Question.ask<string>({ ...deletion, answers: [{ label: 'Keep' }, { label: 'Delete', tone: 'danger', value: 'deleted' }], dismissValue: 'later' }));
        yield* expectVisible('Delete sheet?');
        yield* click('Keep');
        assert.strictEqual(yield* Fiber.join(dismissedAnswer), 'later');
    }, Effect.provide(services)),
);

it.live(
    'says in place that an answer broke, logs why, and stays for another one',
    Effect.fnUntraced(function* () {
        const logged = yield* Queue.unbounded<unknown>();
        yield* Effect.provide(mountPage(), Logger.layer([Logger.map(Logger.formatStructured, ({ level, message }) => Queue.offerUnsafe(logged, [level, message]))]));
        const answer = yield* Effect.forkChild(
            Question.ask({
                ...deletion,
                answers: [
                    { label: 'Keep', value: 'kept' },
                    { label: 'Delete', tone: 'danger', effect: Effect.die('The disk is gone') },
                ],
            }),
        );
        yield* expectVisible('Delete sheet?');
        yield* click('Delete');
        yield* Effect.promise(() => expect.element(page.getByRole('alertdialog').getByRole('alert')).toHaveTextContent('That did not work'));
        assert.deepStrictEqual(yield* Queue.take(logged), ['ERROR', 'The disk is gone']);
        yield* click('Keep');
        assert.strictEqual(yield* Fiber.join(answer), 'kept');
    }, Effect.provide(services)),
);

it.live(
    'stays open while an answer does its work, says a refusal in place, and lets the person try again',
    Effect.fnUntraced(function* () {
        yield* mountPage();
        const first = yield* Deferred.make<string, string>();
        const second = yield* Deferred.make<string, string>();
        const attempts = yield* Queue.make<typeof first>();
        yield* Queue.offerAll(attempts, [first, second]);
        const answer = yield* Effect.forkChild(
            Question.ask({
                ...deletion,
                answers: [
                    { label: 'Keep', value: 'kept' },
                    { label: 'Delete', tone: 'danger', effect: Effect.flatMap(Queue.take(attempts).pipe(Effect.orDie), Deferred.await) },
                ],
            }),
        );
        yield* expectVisible('Delete sheet?');
        yield* click('Delete');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Delete', includeHidden: false }).last()).toHaveAttribute('aria-busy', 'true'));
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* expectVisible('Delete sheet?');
        yield* Deferred.fail(first, 'The sheet is open elsewhere');
        yield* Effect.promise(() => expect.element(page.getByRole('alert').filter({ hasText: 'The sheet is open elsewhere' })).toBeVisible());
        yield* click('Delete');
        yield* Deferred.succeed(second, 'deleted');
        assert.strictEqual(yield* Fiber.join(answer), 'deleted');
        yield* expectAbsent('Delete sheet?');
    }, Effect.provide(services)),
);

it.live(
    'settles once where the work of an answer ends as the question leaves, and still shows its failure',
    Effect.fnUntraced(function* () {
        const container = yield* mountPage();
        const work = yield* Deferred.make<string, string>();
        const answer = yield* Effect.forkChild(
            Question.ask({
                title: 'Rename?',
                answers: [
                    { label: 'Keep', value: 'kept' },
                    { label: 'Suggest', effect: Deferred.await(work) },
                ],
                form: (h, submit) => h.button.attr('type', 'button').on('click', submit('typed')).children('Use mine'),
            }),
        );
        yield* expectVisible('Rename?', 'dialog');
        yield* click('Suggest', 'dialog');
        yield* attachElement('style', { textContent: ':root { --motion-spatial: 600s linear; --motion-effects: 600s linear }' });
        yield* click('Use mine', 'dialog');
        assert.strictEqual(yield* Fiber.join(answer), 'typed');
        yield* Deferred.fail(work, 'No name is free');
        yield* Effect.promise(() => expect.poll(() => container.querySelector(".part-Overlay [role='alert']")?.textContent).toBe('No name is free'));
    }, Effect.provide(services)),
);

it.live(
    'sends the message of the answer pressed, none for a dismissal, and answers inside the page alike',
    Effect.fnUntraced(function* () {
        yield* mountPage();
        const state = (text: string) => Effect.promise(() => expect.element(page.getByLabelText('State')).toHaveTextContent(text));
        const ask = Effect.promise(() => page.getByRole('main').getByRole('button', { name: 'Delete' }).click());
        yield* ask;
        yield* expectVisible('Delete sheet?');
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* expectAbsent('Delete sheet?');
        yield* state('asking');
        yield* ask;
        yield* expectVisible('Delete sheet?');
        yield* click('Delete');
        yield* state('deleted');
        yield* expectAbsent('Delete sheet?');
        yield* Effect.promise(() => page.getByRole('region', { name: 'Run the tests?' }).getByRole('button', { name: 'Skip' }).click());
        yield* state('kept');
        yield* Effect.promise(() => page.getByRole('region', { name: 'Run the tests?' }).getByRole('button', { name: 'Run' }).click());
        yield* state('deleted');
    }, Effect.provide(services)),
);

it.live(
    'dims the page once, however many overlays stand above each other, and closes the front one alone',
    Effect.fnUntraced(function* () {
        const container = yield* mountPage(true);
        yield* expectVisible('Editor', 'dialog');
        const renameAnswer = yield* Effect.forkChild(Question.ask({ title: 'Rename?', answers: [{ label: 'Rename', value: 'renamed' }] }));
        yield* expectVisible('Rename?', 'dialog');
        const deleteAnswer = yield* Effect.forkChild(Question.ask({ ...deletion, answers: deletionAnswers, dismissValue: 'later' }));
        yield* expectVisible('Delete sheet?');
        const paintedBackdrops = [...container.querySelectorAll('.part-backdrop')].map((backdrop) => getComputedStyle(backdrop).backgroundColor).filter((color) => color !== 'rgba(0, 0, 0, 0)');
        assert.lengthOf(paintedBackdrops, 1);
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        assert.strictEqual(yield* Fiber.join(deleteAnswer), 'later');
        yield* expectAbsent('Delete sheet?');
        yield* click('Rename', 'dialog');
        assert.strictEqual(yield* Fiber.join(renameAnswer), 'renamed');
        yield* expectVisible('Editor', 'dialog');
    }, Effect.provide(services)),
);

it.live(
    'asks beside the element it is about, with the harmless answer in focus, and leaves with the answer',
    Effect.fnUntraced(function* () {
        const container = yield* mountPage();
        const button = container.querySelector('button');
        yield* Effect.sync(() => button?.setAttribute('id', 'delete-sheet'));
        const answer = yield* Effect.forkChild(Question.ask({ ...deletion, anchor: 'delete-sheet', answers: deletionAnswers }));
        yield* expectVisible('Delete sheet?', 'dialog');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Keep' })).toHaveFocus());
        yield* Effect.promise(() => expect.poll(() => Math.abs((container.querySelector('.part-Popover-popup')?.getBoundingClientRect().top ?? 0) - (button?.getBoundingClientRect().bottom ?? 0))).toBeLessThan(24));
        yield* click('Keep', 'dialog');
        assert.strictEqual(yield* Fiber.join(answer), 'kept');
        yield* expectAbsent('Delete sheet?', 'dialog');
        yield* Effect.promise(() => expect.poll(() => container.querySelector('.part-Overlay')?.childElementCount).toBe(0));
    }, Effect.provide(services)),
);

it.live(
    'holds a second question back until its lane is free, and closes one whose asker is gone',
    Effect.fnUntraced(function* () {
        yield* mountPage();
        const semaphore = yield* Semaphore.make(1);
        const ask = (title: string) => Overlay.open<string>((h, overlay) => OverlayDialog(h, { ...overlay, title, children: () => h.button.attr('type', 'button').on('click', overlay.answer(title)).children('Answer') }), { semaphore, dismiss: () => Effect.succeedNone });
        const first = yield* Effect.forkChild(ask('First'));
        yield* expectVisible('First', 'dialog');
        const second = yield* Effect.forkChild(ask('Second'));
        yield* Effect.promise(() => userEvent.keyboard('{Escape}'));
        yield* expectVisible('First', 'dialog');
        yield* expectAbsent('Second', 'dialog');
        yield* click('Answer', 'dialog');
        assert.strictEqual(yield* Fiber.join(first), 'First');
        yield* expectVisible('Second', 'dialog');
        yield* Fiber.interrupt(second);
        yield* expectAbsent('Second', 'dialog');
    }, Effect.provide(services)),
);

it.live(
    'fails at once where no host stands, and leaves nothing behind for one that comes later',
    Effect.fnUntraced(function* () {
        assert.strictEqual((yield* Effect.flip(Question.ask({ ...deletion, answers: deletionAnswers }))).reason._tag, 'Unhosted');
        yield* mountPage();
        yield* Effect.sleep('50 millis');
        yield* expectAbsent('Delete sheet?');
    }, Effect.provide(services)),
);
