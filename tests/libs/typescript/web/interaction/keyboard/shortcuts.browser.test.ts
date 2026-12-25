import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { getHotkeyManager } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { ShortcutsCases } from '#/keyboard/shortcuts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.tap(openCase(ShortcutsCases.page), () => Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 5)));

const title = page.getByRole('textbox', { name: 'Title' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'runs a chord, a sequence and a symbol typed with Shift, each once while held',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* open;
        yield* keys('{ControlOrMeta>}{k>3/}{/ControlOrMeta}');
        yield* keys('gl');
        yield* keys('?');
        yield* reads('Reports', 'search layers help');
    }),
);

it.live(
    'leaves letters to a text field, where a chord still runs',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* open;
        yield* Effect.promise(() => userEvent.click(title));
        yield* keys('nagl');
        yield* Effect.promise(() => expect.element(title).toHaveValue('nagl'));
        yield* keys('{ControlOrMeta>}k{/ControlOrMeta}');
        yield* reads('Reports', 'search');
    }),
);

it.live(
    'waits behind an open modal dialog and returns when it closes',
    Effect.fnUntraced(function* () {
        const { container, keys, reads } = yield* open;
        const dialog = document.createElement('dialog');
        container.append(dialog);
        dialog.showModal();
        yield* keys('n');
        dialog.close();
        yield* keys('n');
        yield* reads('Reports', 'note');
    }),
);
