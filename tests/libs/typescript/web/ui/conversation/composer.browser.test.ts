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
    return { container, field, chord, keys, point, within, draft: (text: string) => reads('Draft', text), said: (text: string) => reads('Said', text) };
});

const options = () =>
    page
        .getByRole('option')
        .elements()
        .map((option) => `${option.querySelector('[part~=label]')?.textContent}${option.getAttribute('aria-selected') === 'true' ? '*' : ''}`);

const lists = (names: readonly string[]) => Effect.promise(() => expect.poll(options).toStrictEqual(names));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'sends by Enter, breaks a line with Shift, and sends no blank draft',
    Effect.fnUntraced(function* () {
        const { keys, draft, said } = yield* open(ComposerCases.idle);
        yield* keys('  {Enter}');
        yield* draft('  ');
        yield* said('');
        yield* keys('one{Shift>}{Enter}{/Shift}two{Enter}');

        yield* said('sent   one\ntwo');
        yield* draft('');
    }, Effect.scoped),
);

it.live(
    'offers people by the first letters of any of their names, and keeps the chosen one through later edits',
    Effect.fnUntraced(function* () {
        const { container, field, keys, draft } = yield* open(ComposerCases.idle);
        yield* keys('Ask @a');
        yield* lists(['Ada*', 'Adam Ásgeirsson']);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* keys('{ArrowUp}');
        yield* lists(['Ada', 'Adam Ásgeirsson*']);
        yield* keys('{ArrowDown}{Enter}');
        yield* draft('Ask |<@Ada>| ');
        yield* lists([]);
        yield* keys('today');
        yield* draft('Ask |<@Ada>| today');
        yield* keys('{Home}Please ');
        yield* draft('Please Ask |<@Ada>| today');
        yield* Effect.promise(() => userEvent.fill(field, 'Please Ask @Adam today'));

        yield* draft('Please Ask @Adam today');
    }, Effect.scoped),
);

it.live(
    'keeps its list closed after Escape until a sign is typed anew, and leaves an address alone',
    Effect.fnUntraced(function* () {
        const { keys, draft } = yield* open(ComposerCases.idle);
        yield* keys('@z');
        yield* lists(['Zoe*']);
        yield* keys('{Escape}o');
        yield* draft('@zo');
        yield* lists([]);
        yield* keys('{Shift>}{Home}{/Shift}{Delete}');
        yield* draft('');
        yield* keys('me@z');
        yield* draft('me@z');
        yield* lists([]);
        yield* keys(' @z');

        yield* lists(['Zoe*']);
    }, Effect.scoped),
);

it.live(
    'takes several people from one list by Shift+Enter',
    Effect.fnUntraced(function* () {
        const { keys, draft } = yield* open(ComposerCases.idle);
        yield* keys('@a');
        yield* lists(['Ada*', 'Adam Ásgeirsson']);
        yield* keys('{Shift>}{Enter}{/Shift}');
        yield* draft('<@Ada>| @a');
        yield* lists(['Ada*', 'Adam Ásgeirsson']);
        yield* keys('{ArrowDown}{Enter}');

        yield* draft('<@Ada>| |<@Adam Ásgeirsson>| ');
        yield* lists([]);
    }, Effect.scoped),
);

it.live(
    'deletes a mention as one piece and restores it by undo',
    Effect.fnUntraced(function* () {
        const { chord, keys, draft } = yield* open(ComposerCases.idle);
        yield* keys('@z');
        yield* lists(['Zoe*']);
        yield* keys('{Enter}');
        yield* draft('<@Zoe>| ');
        yield* keys('{ArrowLeft}{Backspace}');
        yield* draft(' ');
        yield* chord('z');

        yield* draft('<@Zoe>| ');
    }, Effect.scoped),
);

it.live(
    'takes a suggested end by word or whole',
    Effect.fnUntraced(function* () {
        const { field, keys, draft, said } = yield* open(ComposerCases.completing);
        const suggests = (text: string) => Effect.promise(() => expect.element(field).toHaveAttribute('data-suggestion', text));
        yield* keys('Draw');
        yield* suggests(' the north facade');
        yield* keys('{ArrowRight}');
        yield* draft('Draw the');
        yield* suggests(' north facade');
        yield* keys('{Tab}');

        yield* draft('Draw the north facade');
        yield* said('accepted true');
        yield* Effect.promise(() => expect.element(field).not.toHaveAttribute('data-suggestion'));
    }, Effect.scoped),
);

it.live(
    'drops a suggested end by Escape',
    Effect.fnUntraced(function* () {
        const { field, keys, draft, said } = yield* open(ComposerCases.completing);
        yield* keys('Draw');
        yield* Effect.promise(() => expect.element(field).toHaveAttribute('data-suggestion', ' the north facade'));
        yield* keys('{Escape}');

        yield* said('refused');
        yield* draft('Draw');
        yield* Effect.promise(() => expect.element(field).not.toHaveAttribute('data-suggestion'));
    }, Effect.scoped),
);

it.live(
    'turns Send into Stop while it is busy, queues a new draft, and leaves the caret where it was',
    Effect.fnUntraced(function* () {
        const { field, keys, said } = yield* open(ComposerCases.busy);
        yield* Effect.promise(() => expect.element(page.getByText('And then this')).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Send next' })).not.toBeInTheDocument());
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Stop' })));
        yield* said('stopped');
        yield* Effect.promise(() => expect.element(field).toHaveFocus());
        yield* keys('later');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Send next' })));

        yield* said('sent later');
        yield* Effect.promise(() => expect.element(field).toHaveFocus());
    }, Effect.scoped),
);

it.live(
    'attaches files beside the text and takes one back',
    Effect.fnUntraced(function* () {
        const { keys, draft, said } = yield* open(ComposerCases.idle);
        yield* keys('Plans');
        yield* Effect.promise(() => userEvent.upload(page.getByLabelText('Attach files'), [new File(['a'], 'plan.txt', { type: 'text/plain' }), new File(['b'], 'section.txt', { type: 'text/plain' })]));
        yield* draft('Plans|[plan.txt]|[section.txt]');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Remove plan.txt' })));
        yield* draft('Plans|[section.txt]');
        yield* keys('{Enter}');

        yield* said('sent Plans|[section.txt]');
    }, Effect.scoped),
);

it.live(
    'attaches pasted files beside the text',
    Effect.fnUntraced(function* () {
        const { field, keys, draft } = yield* open(ComposerCases.idle);
        yield* keys('Plans');
        const clipboardData = new DataTransfer();
        clipboardData.items.add(new File(['a'], 'plan.txt', { type: 'text/plain' }));
        field.element().dispatchEvent(Object.defineProperty(new ClipboardEvent('paste', { bubbles: true, cancelable: true }), 'clipboardData', { value: clipboardData }));

        yield* draft('Plans|[plan.txt]');
    }, Effect.scoped),
);

it.live(
    'records from the press: a tap stays on until the next one, a hold ends with the hand, and a slide away cancels',
    Effect.fnUntraced(function* () {
        const { point, within, said } = yield* open(ComposerCases.voice);
        const at = within(page.getByRole('button', { name: 'Speak' }));
        const down = { ...at(10, 10), keys: '[MouseLeft>]' };
        const up = { keys: '[/MouseLeft]' };
        yield* point(down);
        yield* said('started');
        yield* point(up);
        yield* Effect.sleep('400 millis');
        yield* said('started');
        yield* point(down, up);
        yield* said('ended false');
        yield* point(down);
        yield* said('started');
        yield* Effect.sleep('500 millis');
        yield* point(up);
        yield* said('ended false');
        yield* point(down);
        yield* said('started');
        yield* point(at(-90, 10));

        yield* said('ended true');
        yield* point(up);
    }, Effect.scoped),
);
