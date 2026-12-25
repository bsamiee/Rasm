import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { FocusScopeCases } from '#/focus/scope.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string) => page.getByRole('button', { name, exact: true });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps Tab in a region of an open dialog, then gives focus back to what opened each',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(FocusScopeCases.nested);
        yield* Effect.promise(() => userEvent.click(button('Sheet settings')));
        yield* Effect.promise(() => userEvent.click(button('Edit title')));
        yield* focused(page.getByRole('textbox', { name: 'Title text' }));
        yield* keys('{Tab}');
        yield* focused(button('Done'));
        yield* keys('{Tab}');
        yield* focused(page.getByRole('textbox', { name: 'Title text' }));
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
        yield* focused(button('Close layers'));
        yield* keys('{Enter}');
        yield* Effect.promise(() => expect.element(button('Layer styles')).not.toBeInTheDocument());
        yield* focused(button('Close layers'));
        yield* keys('{Tab}{Enter}');
        yield* focused(button('Layers'));
    }),
);
