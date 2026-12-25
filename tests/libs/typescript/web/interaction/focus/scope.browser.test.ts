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
        const { focused, keys } = yield* openCase(FocusScopeCases.nested);
        yield* Effect.promise(() => userEvent.click(button('Sheet settings')));
        yield* Effect.promise(() => userEvent.click(button('Edit title')));
        yield* focused(textbox('Title text'));
        yield* keys('{Tab}');
        yield* focused(button('Done'));
        yield* keys('{Tab}');
        yield* focused(textbox('Title text'));
        yield* keys('{Shift>}{Tab}{/Shift}{Enter}');
        yield* focused(button('Edit title'));
        yield* keys('{Tab}');
        yield* focused(button('Close'));
        yield* keys('{Escape}');
        yield* focused(button('Sheet settings'));
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
    }),
);

it.live(
    'gives focus back past a panel that closed before the one it opened',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(FocusScopeCases.side);
        yield* keys('{Tab}{Enter}');
        yield* focused(button('Layer styles'));
        yield* keys('{Enter}');
        yield* focused(textbox('Style name'));
        yield* keys('{Shift>}{Tab}{/Shift}{Enter}');
        yield* Effect.promise(() => expect.element(button('Layer styles')).not.toBeInTheDocument());
        yield* focused(button('Close layers'));
        yield* keys('{Tab}{Tab}{Enter}');
        yield* focused(button('Layers'));
    }),
);

it.live.each([
    { closes: 'beside a panel it opened, once a person came back to it', way: ['Layer styles', 'Hide layers'] },
    { closes: 'in the step that opens the next', way: ['On to styles', 'Close styles'] },
])('gives focus back from a panel that closes $closes', ({ way }) =>
    Effect.gen(function* () {
        const { focused } = yield* openCase(FocusScopeCases.side);
        yield* Effect.forEach(['Layers', ...way], (name) => Effect.promise(() => userEvent.click(button(name))), { discard: true });
        yield* focused(button('Layers'));
    }),
);

it.live(
    'leaves focus and caret in a field a person went to or came from when the panel closes',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(FocusScopeCases.side);
        const field = textbox('Filter');
        yield* keys('{Tab}{Enter}');
        yield* focused(button('Layer styles'));
        yield* Effect.promise(() => userEvent.click(field));
        yield* keys('r');
        yield* Effect.promise(() => expect.element(button('Layer styles')).not.toBeInTheDocument());
        yield* keys('oo{ArrowDown}');
        yield* focused(button('Layer styles'));
        yield* Effect.promise(() => userEvent.click(button('Hide layers')));
        yield* focused(field);
        yield* keys('f');
        yield* Effect.promise(() => expect.element(field).toHaveValue('roof'));
    }),
);

it.live(
    'holds Tab in a panel and in what was opened from it, and in the panel alone after that',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(FocusScopeCases.held);
        yield* keys('{Tab}{Enter}');
        yield* focused(button('Layer styles'));
        yield* keys('{Enter}');
        yield* focused(textbox('Style name'));
        yield* keys('{Tab}{Tab}');
        yield* focused(button('Layer styles'));
        yield* keys('{Shift>}{Tab}{/Shift}{Enter}');
        yield* focused(button('Layer styles'));
        yield* keys('{Shift>}{Tab}{/Shift}');
        yield* focused(button('Hide layers'));
    }),
);

it.live.each([
    { ends: 'turns disabled', state: 'side' },
    { ends: 'is folded away', state: 'held' },
] as const)('keeps focus in a region whose pressed control $ends', ({ state }) =>
    Effect.gen(function* () {
        const { focused, keys } = yield* openCase(FocusScopeCases[state]);
        yield* keys('{Tab}{Enter}');
        yield* focused(button('Layer styles'));
        yield* keys('{Tab}{Enter}');
        yield* focused(page.getByRole('group', { name: 'Layers' }));
        yield* keys('{Tab}');
        yield* focused(button('Layer styles'));
    }),
);
