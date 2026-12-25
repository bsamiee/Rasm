import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { defineAppHotkeys, getHotkeyManager, provideAppHotkeys } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { ShortcutsCases } from '#/keyboard/shortcuts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.tap(openCase(ShortcutsCases.page), () => Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 8)));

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
    'waits behind every dialog that covers the page, native or drawn',
    Effect.fnUntraced(function* () {
        const { chord, container, heard, keys, reads } = yield* open;
        const native = document.createElement('dialog');
        container.append(native);
        native.showModal();
        yield* keys('n');
        native.close();
        yield* keys('?');
        yield* reads('Reports', 'help');
        const pressed = yield* heard('keydown');
        const settings = page.getByRole('dialog', { name: 'Sheet settings' });
        yield* chord('{e>12/}');
        yield* Effect.promise(() => expect.element(settings).toBeVisible());
        assert.isTrue(
            pressed()
                .filter(({ key }) => key === 'e')
                .every(({ defaultPrevented }) => defaultPrevented),
        );
        yield* keys('n{Escape}');
        yield* Effect.promise(() => expect.element(settings).not.toBeInTheDocument());
        yield* keys('?');
        yield* reads('Reports', 'help settings help');
    }),
);

it.live(
    'keeps a key refused until it is let go, though its dialog closes under it',
    Effect.fnUntraced(function* () {
        const { container, heard, keys, reads } = yield* open;
        const pressed = yield* heard('keydown');
        const native = document.createElement('dialog');
        container.append(native);
        native.showModal();
        globalThis.addEventListener('keydown', () => native.close(), { once: true });
        yield* keys('{n>4/}');
        assert.isFalse(native.open);
        assert.deepStrictEqual(
            pressed().map(({ repeat, defaultPrevented }) => [repeat, defaultPrevented]),
            [
                [false, false],
                [true, false],
                [true, false],
                [true, false],
            ],
        );
        yield* keys('?n');
        yield* reads('Reports', 'help note');
    }),
);

it.live(
    'follows a shortcut a person binds anew, without a new view',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* open;
        const { store } = yield* Effect.acquireRelease(
            Effect.sync(() => provideAppHotkeys(defineAppHotkeys({ note: { hotkey: 'N' } }))),
            ({ dispose }) => Effect.sync(dispose),
        );
        store.setCustomHotkey('note', 'M');
        yield* keys('nm');
        yield* reads('Reports', 'note');
        store.resetCustomHotkeys();
        yield* keys('mn');
        yield* reads('Reports', 'note note');
    }),
);

it.live(
    'holds the hand while Space is down, takes the key from the page, and leaves it to a text field',
    Effect.fnUntraced(function* () {
        const { heard, keys, reads } = yield* openCase(ShortcutsCases.canvas);
        yield* Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 1));
        const pressed = yield* heard('keydown');
        yield* keys('{ >3}');
        yield* reads('Reports', 'takes pan');
        yield* keys('{Shift}{/ }');
        yield* reads('Reports', 'takes pan, leaves pan');
        assert.deepStrictEqual(
            pressed()
                .filter(({ key }) => key === ' ')
                .map(({ defaultPrevented }) => defaultPrevented),
            [true, true, true],
        );
        yield* keys('{Alt>}');
        yield* reads('Reports', 'takes pan, leaves pan, takes measure');
        globalThis.dispatchEvent(new Event('blur'));
        yield* reads('Reports', 'takes pan, leaves pan, takes measure, leaves measure');
        yield* keys('{/Alt}{Control>}{Alt}{/Control}');
        yield* Effect.promise(() => userEvent.click(title));
        yield* keys(' ');
        yield* Effect.promise(() => expect.element(title).toHaveValue(' '));
        yield* reads('Reports', 'takes pan, leaves pan, takes measure, leaves measure');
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
