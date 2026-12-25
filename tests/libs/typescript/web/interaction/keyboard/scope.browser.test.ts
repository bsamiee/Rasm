import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { getHotkeyManager } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { KeyScopeCases } from '#/keyboard/scope.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = (state: keyof typeof KeyScopeCases) => Effect.tap(openCase(KeyScopeCases[state]), () => Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 4)));

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'runs a key two panes share in the one last pressed or focused, and in neither after a press beside them',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* open('panes');
        yield* keys('{Delete}?');
        yield* reads('Reports', 'help');
        yield* press('Rename styles');
        yield* keys('{Delete}');
        yield* reads('Reports', 'help style');
        yield* press('Rename layers');
        yield* keys('{Delete}{Tab}{Delete}');
        yield* reads('Reports', 'help style layer style');
        yield* Effect.promise(() => userEvent.click(page.getByText('Sheet A-101')));
        yield* keys('{Delete}?');
        yield* reads('Reports', 'help style layer style help');
    }),
);

it.live(
    'gives an open question every key until it closes',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* open('asking');
        yield* keys('?k');
        yield* reads('Reports', 'keep');
        yield* press('Ask');
        yield* keys('k?');
        yield* reads('Reports', 'keep help');
    }),
);

it.live(
    'names the scope an element stands in, and the page outside any',
    Effect.fnUntraced(function* () {
        yield* open('panes');
        const scopes = [page.getByRole('button', { name: 'Rename styles' }), page.getByRole('region', { name: 'layers' }), page.getByText('Sheet A-101')].map((locator) => KeyScope.of(locator.element()));
        assert.deepStrictEqual(scopes, ['styles', 'layers', 'global']);
    }),
);
