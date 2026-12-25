import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { FocusScopeCases } from '#/focus/scope.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string) => page.getByRole('button', { name, exact: true });

const textbox = (name: string) => page.getByRole('textbox', { name });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps Tab in a region of an open dialog, then gives focus back to what opened each',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(FocusScopeCases.nested);
        yield* Effect.promise(() => userEvent.click(button('Sheet settings')));
        yield* Effect.promise(() => userEvent.click(button('Edit title')));
        yield* expectFocus(textbox('Title text'));
        yield* keyboard('{Tab}');
        yield* expectFocus(button('Done'));
        yield* keyboard('{Tab}');
        yield* expectFocus(textbox('Title text'));
        yield* keyboard('{Shift>}{Tab}{/Shift}{Enter}');
        yield* expectFocus(button('Edit title'));
        yield* keyboard('{Tab}');
        yield* expectFocus(button('Close'));
        yield* keyboard('{Escape}');
        yield* expectFocus(button('Sheet settings'));
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
    }),
);

it.live(
    'gives focus back past a panel that closed before the one it opened',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(FocusScopeCases.side);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(button('Layer styles'));
        yield* keyboard('{Enter}');
        yield* expectFocus(textbox('Style name'));
        yield* keyboard('{Shift>}{Tab}{/Shift}{Enter}');
        yield* Effect.promise(() => expect.element(button('Layer styles')).not.toBeInTheDocument());
        yield* expectFocus(button('Close layers'));
        yield* keyboard('{Tab}{Tab}{Enter}');
        yield* expectFocus(button('Layers'));
    }),
);

it.live.each([
    { closes: 'beside a panel it opened, once a person came back to it', way: ['Layer styles', 'Hide layers'] },
    { closes: 'in the step that opens the next', way: ['On to styles', 'Close styles'] },
])('gives focus back from a panel that closes $closes', ({ way }) =>
    Effect.gen(function* () {
        const { expectFocus } = yield* openCase(FocusScopeCases.side);
        yield* Effect.forEach(['Layers', ...way], (name) => Effect.promise(() => userEvent.click(button(name))), { discard: true });
        yield* expectFocus(button('Layers'));
    }),
);

it.live(
    'leaves focus and caret in a field a person went to or came from when the panel closes',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(FocusScopeCases.side);
        const field = textbox('Filter');
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(button('Layer styles'));
        yield* Effect.promise(() => userEvent.click(field));
        yield* keyboard('r');
        yield* Effect.promise(() => expect.element(button('Layer styles')).not.toBeInTheDocument());
        yield* keyboard('oo{ArrowDown}');
        yield* expectFocus(button('Layer styles'));
        yield* Effect.promise(() => userEvent.click(button('Hide layers')));
        yield* expectFocus(field);
        yield* keyboard('f');
        yield* Effect.promise(() => expect.element(field).toHaveValue('roof'));
    }),
);

it.live(
    'holds Tab in a panel and in what was opened from it, and in the panel alone after that',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard } = yield* openCase(FocusScopeCases.held);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(button('Layer styles'));
        yield* keyboard('{Enter}');
        yield* expectFocus(textbox('Style name'));
        yield* keyboard('{Tab}{Tab}');
        yield* expectFocus(button('Layer styles'));
        yield* keyboard('{Shift>}{Tab}{/Shift}{Enter}');
        yield* expectFocus(button('Layer styles'));
        yield* keyboard('{Shift>}{Tab}{/Shift}');
        yield* expectFocus(button('Hide layers'));
    }),
);

it.live.each([
    { ends: 'turns disabled', state: 'side' },
    { ends: 'is folded away', state: 'held' },
] as const)('keeps focus in a region whose pressed control $ends', ({ state }) =>
    Effect.gen(function* () {
        const { expectFocus, keyboard } = yield* openCase(FocusScopeCases[state]);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(button('Layer styles'));
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(page.getByRole('group', { name: 'Layers' }));
        yield* keyboard('{Tab}');
        yield* expectFocus(button('Layer styles'));
    }),
);
