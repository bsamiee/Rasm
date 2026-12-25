import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ComposerCases } from '#/conversation/composer.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.fnUntraced(function* (state: (typeof ComposerCases)[keyof typeof ComposerCases]) {
    const { container, chord, keys, point, within, reads } = yield* openCase(state);
    const field = page.getByRole('textbox', { name: 'Ask the agent' });
    yield* Effect.promise(() => userEvent.click(field));
    return { container, field, chord, keys, point, within, expectDraft: (text: string) => reads('Draft', text), expectEvent: (text: string) => reads('Last event', text) };
});

const options = () =>
    page
        .getByRole('option')
        .elements()
        .map((option) => `${option.querySelector('[part~=label]')?.textContent}${option.getAttribute('aria-selected') === 'true' ? '*' : ''}`);

const expectOptions = (names: readonly string[]) => Effect.promise(() => expect.poll(options).toStrictEqual(names));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'sends by Enter, breaks a line with Shift, and sends no blank draft',
    Effect.fnUntraced(function* () {
        const { keys, expectDraft, expectEvent } = yield* open(ComposerCases.idle);
        yield* keys('  {Enter}');
        yield* expectDraft('  ');
        yield* expectEvent('');
        yield* keys('one{Shift>}{Enter}{/Shift}two{Enter}');

        yield* expectEvent('sent   one\ntwo');
        yield* expectDraft('');
    }, Effect.scoped),
);

it.live(
    'offers people by the first letters of any of their names, and keeps the chosen one through later edits',
    Effect.fnUntraced(function* () {
        const { container, field, keys, expectDraft } = yield* open(ComposerCases.idle);
        yield* keys('Ask @a');
        yield* expectOptions(['Ada*', 'Adam Ásgeirsson']);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* keys('{ArrowUp}');
        yield* expectOptions(['Ada', 'Adam Ásgeirsson*']);
        yield* keys('{ArrowDown}{Enter}');
        yield* expectDraft('Ask |<@Ada>| ');
        yield* expectOptions([]);
        yield* keys('today');
        yield* expectDraft('Ask |<@Ada>| today');
        yield* keys('{Home}Please ');
        yield* expectDraft('Please Ask |<@Ada>| today');
        yield* Effect.promise(() => userEvent.fill(field, 'Please Ask @Adam today'));

        yield* expectDraft('Please Ask @Adam today');
    }, Effect.scoped),
);

it.live(
    'keeps its list closed after Escape until a sign is typed anew, and leaves an address alone',
    Effect.fnUntraced(function* () {
        const { keys, expectDraft } = yield* open(ComposerCases.idle);
        yield* keys('@z');
        yield* expectOptions(['Zoe*']);
        yield* keys('{Escape}o');
        yield* expectDraft('@zo');
        yield* expectOptions([]);
        yield* keys('{Shift>}{Home}{/Shift}{Delete}');
        yield* expectDraft('');
        yield* keys('me@z');
        yield* expectDraft('me@z');
        yield* expectOptions([]);
        yield* keys(' @z');

        yield* expectOptions(['Zoe*']);
    }, Effect.scoped),
);

it.live(
    'takes several people from one list by Shift+Enter',
    Effect.fnUntraced(function* () {
        const { keys, expectDraft } = yield* open(ComposerCases.idle);
        yield* keys('@a');
        yield* expectOptions(['Ada*', 'Adam Ásgeirsson']);
        yield* keys('{Shift>}{Enter}{/Shift}');
        yield* expectDraft('<@Ada>| @a');
        yield* expectOptions(['Ada*', 'Adam Ásgeirsson']);
        yield* keys('{ArrowDown}{Enter}');

        yield* expectDraft('<@Ada>| |<@Adam Ásgeirsson>| ');
        yield* expectOptions([]);
    }, Effect.scoped),
);

it.live(
    'deletes a mention as one piece and restores it by undo',
    Effect.fnUntraced(function* () {
        const { chord, keys, expectDraft } = yield* open(ComposerCases.idle);
        yield* keys('@z');
        yield* expectOptions(['Zoe*']);
        yield* keys('{Enter}');
        yield* expectDraft('<@Zoe>| ');
        yield* keys('{ArrowLeft}{Backspace}');
        yield* expectDraft(' ');
        yield* chord('z');

        yield* expectDraft('<@Zoe>| ');
    }, Effect.scoped),
);

it.live(
    'takes a suggested end by word or whole',
    Effect.fnUntraced(function* () {
        const { field, keys, expectDraft, expectEvent } = yield* open(ComposerCases.completing);
        const suggests = (text: string) => Effect.promise(() => expect.element(field).toHaveAttribute('data-suggestion', text));
        yield* keys('Draw');
        yield* suggests(' the north facade');
        yield* keys('{ArrowRight}');
        yield* expectDraft('Draw the');
        yield* suggests(' north facade');
        yield* keys('{Tab}');

        yield* expectDraft('Draw the north facade');
        yield* expectEvent('accepted true');
        yield* Effect.promise(() => expect.element(field).not.toHaveAttribute('data-suggestion'));
    }, Effect.scoped),
);

it.live(
    'drops a suggested end by Escape',
    Effect.fnUntraced(function* () {
        const { field, keys, expectDraft, expectEvent } = yield* open(ComposerCases.completing);
        yield* keys('Draw');
        yield* Effect.promise(() => expect.element(field).toHaveAttribute('data-suggestion', ' the north facade'));
        yield* keys('{Escape}');

        yield* expectEvent('refused');
        yield* expectDraft('Draw');
        yield* Effect.promise(() => expect.element(field).not.toHaveAttribute('data-suggestion'));
    }, Effect.scoped),
);

it.live(
    'turns Send into Stop while it is busy, queues a new draft, and leaves the caret where it was',
    Effect.fnUntraced(function* () {
        const { field, keys, expectEvent } = yield* open(ComposerCases.busy);
        yield* Effect.promise(() => expect.element(page.getByText('And then this')).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Send next' })).not.toBeInTheDocument());
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Stop' })));
        yield* expectEvent('stopped');
        yield* Effect.promise(() => expect.element(field).toHaveFocus());
        yield* keys('later');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Send next' })));

        yield* expectEvent('sent later');
        yield* Effect.promise(() => expect.element(field).toHaveFocus());
    }, Effect.scoped),
);

it.live(
    'attaches files beside the text and takes one back',
    Effect.fnUntraced(function* () {
        const { keys, expectDraft, expectEvent } = yield* open(ComposerCases.idle);
        yield* keys('Plans');
        yield* Effect.promise(() => userEvent.upload(page.getByLabelText('Attach files'), [new File(['a'], 'plan.txt', { type: 'text/plain' }), new File(['b'], 'section.txt', { type: 'text/plain' })]));
        yield* expectDraft('Plans|[plan.txt]|[section.txt]');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Remove plan.txt' })));
        yield* expectDraft('Plans|[section.txt]');
        yield* keys('{Enter}');

        yield* expectEvent('sent Plans|[section.txt]');
    }, Effect.scoped),
);

it.live(
    'attaches pasted files beside the text',
    Effect.fnUntraced(function* () {
        const { field, keys, expectDraft } = yield* open(ComposerCases.idle);
        yield* keys('Plans');
        const clipboardData = new DataTransfer();
        clipboardData.items.add(new File(['a'], 'plan.txt', { type: 'text/plain' }));
        field.element().dispatchEvent(Object.defineProperty(new ClipboardEvent('paste', { bubbles: true, cancelable: true }), 'clipboardData', { value: clipboardData }));

        yield* expectDraft('Plans|[plan.txt]');
    }, Effect.scoped),
);

it.live(
    'records from the press: a tap stays on until the next one, a hold ends with the hand, and a slide away cancels',
    Effect.fnUntraced(function* () {
        const { point, within, expectEvent } = yield* open(ComposerCases.voice);
        const pointAt = within(page.getByRole('button', { name: 'Speak' }));
        const down = { ...pointAt(10, 10), keys: '[MouseLeft>]' };
        const up = { keys: '[/MouseLeft]' };
        yield* point(down);
        yield* expectEvent('started');
        yield* point(up);
        yield* Effect.sleep('400 millis');
        yield* expectEvent('started');
        yield* point(down, up);
        yield* expectEvent('ended false');
        yield* point(down);
        yield* expectEvent('started');
        yield* Effect.sleep('500 millis');
        yield* point(up);
        yield* expectEvent('ended false');
        yield* point(down);
        yield* expectEvent('started');
        yield* point(pointAt(-90, 10));

        yield* expectEvent('ended true');
        yield* point(up);
    }, Effect.scoped),
);

it.live(
    'finds a name in the letters of any keyboard, and keeps the active one in sight',
    Effect.fnUntraced(function* () {
        const { keys, expectDraft } = yield* open(ComposerCases.idle);
        yield* keys('@علي');
        yield* expectOptions(['علی رضایی*']);
        yield* keys('{Enter}');
        yield* expectDraft('<@علی رضایی>| ');
        yield* keys('@');
        yield* Effect.promise(() => expect.poll(() => options().length).toBe(44));
        yield* keys('{ArrowUp}');
        const list = page.getByRole('listbox').element();
        const isInSight = () => {
            const active = page.getByRole('option', { selected: true }).element().getBoundingClientRect();
            const { top, bottom } = list.getBoundingClientRect();

            return active.top >= top - 1 && active.bottom <= bottom + 1;
        };
        yield* Effect.promise(() => expect.poll(isInSight).toBe(true));
        yield* keys('{Enter}');

        yield* expectDraft('<@علی رضایی>| |<@Guest 39>| ');
    }, Effect.scoped),
);

it.live(
    'gives the caret back to a person who sends or stops by key',
    Effect.fnUntraced(function* () {
        const { field, keys, expectEvent } = yield* open(ComposerCases.busy);
        yield* Effect.promise(() => expect.element(page.getByText('roof.txt')).toBeVisible());
        yield* Effect.sync(() => page.getByRole('button', { name: 'Stop' }).element().focus());
        yield* keys('{Enter}');
        yield* expectEvent('stopped');
        yield* Effect.promise(() => expect.element(field).toHaveFocus());
        yield* keys('later');
        yield* Effect.sync(() => page.getByRole('button', { name: 'Send next' }).element().focus());
        yield* keys('{Enter}');

        yield* expectEvent('sent later');
        yield* Effect.promise(() => expect.element(field).toHaveFocus());
    }, Effect.scoped),
);

it.live(
    'tells which files it leaves out, and takes a file again that was taken back',
    Effect.fnUntraced(function* () {
        const { container, expectDraft } = yield* open(ComposerCases.textFiles);
        const input = page.getByLabelText('Attach files');
        yield* Effect.promise(() => userEvent.upload(input, [new File(['a'], 'plan.txt', { type: 'text/plain' }), new File(['b'], 'roof.png', { type: 'image/png' })]));
        yield* expectDraft('[plan.txt]');
        yield* Effect.promise(() => expect.element(page.getByRole('alert')).toHaveTextContent('1 file of a kind that is not accepted'));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Remove plan.txt' })));
        yield* expectDraft('');
        yield* Effect.promise(() => expect.element(input).toHaveValue(''));
        yield* Effect.promise(() => userEvent.upload(input, [new File(['a'], 'plan.txt', { type: 'text/plain' })]));

        yield* expectDraft('[plan.txt]');
        yield* Effect.promise(() => expect.element(page.getByRole('alert')).not.toBeInTheDocument());
    }, Effect.scoped),
);
