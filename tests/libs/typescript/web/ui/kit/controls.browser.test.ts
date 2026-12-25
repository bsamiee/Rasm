import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ControlsCases } from '#/kit/controls.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const amount = page.getByRole('textbox', { name: 'Amount' });

const focus = (role: 'checkbox' | 'radio', name: string) => Effect.sync(() => page.getByRole(role, { name }).element().focus());

const press = (role: 'button' | 'checkbox', name: string) => Effect.promise(() => userEvent.click(page.getByRole(role, { name })));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'steps a price by a cent to the exact cent',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ControlsCases.price);
        yield* Effect.promise(() => userEvent.click(amount));
        yield* keys('{ArrowUp}');
        yield* reads('Value', '3031107.08');
    }),
);

it.live(
    'keeps the amount of a number copied from a page in another language',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(ControlsCases.copied);
        getSelection()?.selectAllChildren(page.getByText('1,234.56').element());
        yield* Effect.promise(() => userEvent.copy());
        yield* Effect.promise(() => userEvent.click(amount));
        yield* Effect.promise(() => userEvent.paste());
        yield* reads('Value', '1234.56');
    }),
);

it.live(
    'tells which text it could not read as a number',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(ControlsCases.american);
        yield* Effect.promise(() => userEvent.fill(amount, '12a'));
        yield* reads('Reports', 'unread 12a');
    }),
);

it.live(
    'reads a slash typed for the decimal mark of a Persian number',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* openCase(ControlsCases.persian);
        yield* Effect.promise(() => userEvent.click(amount));
        yield* keys('12/5');
        yield* reads('Value', '12.5');
    }),
);

it.live(
    'takes a sign-in code in Persian digits',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(ControlsCases.code);
        yield* Effect.promise(() => userEvent.fill(page.getByRole('textbox').first(), '۱۲۳۴'));
        yield* reads('Value', '1234');
    }),
);

it.live(
    'takes a drag of a slider back at Escape and saves nothing',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(ControlsCases.opacity);
        const at = within(page.getByTestId('opacity'));
        yield* point({ ...at(40, 20), keys: '[MouseLeft>]' }, at(80, 20));
        yield* reads('Value', '20');
        yield* keys('{Escape}');
        yield* reads('Value', '40');
        yield* point(at(90, 20), { keys: '[/MouseLeft]' });
        yield* reads('Value', '40');
        yield* reads('Reports', '');
    }),
);

it.live(
    'opens no menu from a button that is refused, however it is pressed, and lets the arrow keys pass it',
    Effect.fnUntraced(function* () {
        const { focused, keys, point, within } = yield* openCase(ControlsCases.refused);
        const edit = page.getByRole('button', { name: 'Edit' });
        yield* Effect.sync(() => edit.element().focus());
        yield* point({ ...within(edit)(10, 10), keys: '[MouseLeft]' });
        yield* keys('{Enter}{ArrowDown}{ArrowRight}');
        yield* focused(page.getByRole('button', { name: 'Print' }));
        yield* Effect.promise(() => expect.element(edit).toHaveAttribute('aria-expanded', 'false'));
    }),
);

it.live.each([
    { role: 'checkbox', name: 'Terms read' },
    { role: 'radio', name: 'A4' },
] as const)('sends the form by Enter on a $role', ({ role, name }) =>
    Effect.gen(function* () {
        const { keys, reads } = yield* openCase(ControlsCases.order);
        yield* focus(role, name);
        yield* keys('{Enter}');
        yield* reads('Sent', '1');
    }),
);

it.live(
    'ticks every right from a box mixed by a group below it, and not the last mix alone',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(ControlsCases.rights);
        yield* press('checkbox', 'Read');
        yield* press('checkbox', 'All rights');
        yield* reads('Rights', 'Read Write');
        yield* press('checkbox', 'All rights');
        yield* reads('Rights', '');
        yield* press('button', 'Share one layer');
        yield* press('checkbox', 'All rights');
        yield* reads('Rights', 'Read Write');
    }),
);

it.live(
    'asks for a choice in the words a native radio group uses',
    Effect.fnUntraced(function* () {
        yield* openCase(ControlsCases.unsized);
        const native = yield* attachElement('form', { innerHTML: '<input type="radio" name="native" required>' });
        const asks = (group: Element) => Array.map(Array.fromIterable(group.querySelectorAll<HTMLInputElement>('input:invalid')), ({ validationMessage }) => validationMessage);
        assert.lengthOf(asks(native), 1);
        assert.deepStrictEqual(asks(page.getByRole('radiogroup').element()), asks(native));
    }),
);
