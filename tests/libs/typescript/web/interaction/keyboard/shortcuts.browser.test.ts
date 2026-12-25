import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { getHotkeyManager } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { ShortcutsCases } from '#/keyboard/shortcuts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.tap(openCase(ShortcutsCases.page), () => Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 7)));

const title = page.getByRole('textbox', { name: 'Title' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'runs a chord, a sequence and a symbol typed with Shift, each once while held',
    Effect.fnUntraced(function* () {
        const { chord, keys, reads } = yield* open;
        yield* chord('{k>3/}');
        yield* keys('gl');
        yield* keys('?');
        yield* reads('Reports', 'search layers help');
    }),
);

it.live(
    'leaves letters to a text field, where a chord still runs',
    Effect.fnUntraced(function* () {
        const { chord, keys, reads } = yield* open;
        yield* Effect.promise(() => userEvent.click(title));
        yield* keys('nagl');
        yield* Effect.promise(() => expect.element(title).toHaveValue('nagl'));
        yield* chord('k');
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

it.live(
    'takes every repeat of a held chord from the browser, and runs it once',
    Effect.fnUntraced(function* () {
        const { chord, heard, reads } = yield* open;
        const held = yield* heard('keydown');
        yield* chord('{s>4/}');
        yield* reads('Reports', 'save');
        assert.deepStrictEqual(
            held()
                .filter(({ key }) => key === 's')
                .map(({ repeat, defaultPrevented }) => [repeat, defaultPrevented]),
            [
                [false, true],
                [true, true],
                [true, true],
                [true, true],
            ],
        );
    }),
);

it.live(
    'leaves Select all to a focused text field and takes it from the page',
    Effect.fnUntraced(function* () {
        const { chord, heard, reads } = yield* open;
        const held = yield* heard('keydown');
        yield* Effect.promise(() => userEvent.fill(title, 'Section'));
        yield* chord('a');
        yield* Effect.sync(() => title.element().blur());
        yield* chord('a');
        yield* reads('Reports', 'all');
        assert.deepStrictEqual(
            held()
                .filter(({ key }) => key === 'a')
                .map(({ defaultPrevented }) => defaultPrevented),
            [false, true],
        );
    }),
);
