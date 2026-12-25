import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { pressWhileChanging } from '@rasm/testing/web/press-while-changing';
import { defineAppHotkeys, provideAppHotkeys } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { ShortcutsCases } from '#/keyboard/shortcuts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = openCase(ShortcutsCases.page);

const title = page.getByRole('textbox', { name: 'Title' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'runs a chord, a sequence and a symbol typed with Shift, each once while held',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus } = yield* open;
        yield* pressShortcut('{k>3/}');
        yield* keyboard('gl');
        yield* keyboard('?');
        yield* expectStatus('Reports', 'search layers help');
    }),
);

it.live(
    'leaves letters to a text field, where a chord still runs',
    Effect.fnUntraced(function* () {
        const { pressShortcut, keyboard, expectStatus } = yield* open;
        yield* Effect.promise(() => userEvent.click(title));
        yield* keyboard('nagl');
        yield* Effect.promise(() => expect.element(title).toHaveValue('nagl'));
        yield* pressShortcut('k');
        yield* expectStatus('Reports', 'search');
    }),
);

it.live(
    'waits behind every dialog that covers the page, native or drawn',
    Effect.fnUntraced(function* () {
        const { pressShortcut, container, recordEvents, keyboard, expectStatus } = yield* open;
        const native = document.createElement('dialog');
        container.append(native);
        native.showModal();
        yield* keyboard('n');
        native.close();
        yield* keyboard('?');
        yield* expectStatus('Reports', 'help');
        const pressed = yield* recordEvents('keydown');
        const settings = page.getByRole('dialog', { name: 'Sheet settings' });
        yield* pressShortcut('{e>12/}');
        yield* Effect.promise(() => expect.element(settings).toBeVisible());
        assert.isTrue(
            pressed()
                .filter(({ key }) => key === 'e')
                .every(({ defaultPrevented }) => defaultPrevented),
        );
        yield* keyboard('n{Escape}');
        yield* Effect.promise(() => expect.element(settings).not.toBeInTheDocument());
        yield* keyboard('?');
        yield* expectStatus('Reports', 'help settings help');
    }),
);

it.live(
    'keeps a key refused until it is let go, though its dialog closes under it',
    Effect.fnUntraced(function* () {
        const { container, recordEvents, keyboard, expectStatus } = yield* open;
        const pressed = yield* recordEvents('keydown');
        const native = document.createElement('dialog');
        container.append(native);
        native.showModal();
        globalThis.addEventListener('keydown', () => native.close(), { once: true });
        yield* keyboard('{n>4/}');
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
        yield* keyboard('?n');
        yield* expectStatus('Reports', 'help note');
    }),
);

it.live(
    'follows a shortcut a person binds anew, without a new view',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* open;
        const { store } = yield* Effect.acquireRelease(
            Effect.sync(() => provideAppHotkeys(defineAppHotkeys({ note: { hotkey: 'N' } }))),
            ({ dispose }) => Effect.sync(dispose),
        );
        store.setCustomHotkey('note', 'M');
        yield* keyboard('nm');
        yield* expectStatus('Reports', 'note');
        store.resetCustomHotkeys();
        yield* keyboard('mn');
        yield* expectStatus('Reports', 'note note');
    }),
);

it.live(
    'holds the hand while Space is down, takes the key from the page, and leaves it to a text field',
    Effect.fnUntraced(function* () {
        const { recordEvents, keyboard, expectStatus } = yield* openCase(ShortcutsCases.canvas);
        const pressed = yield* recordEvents('keydown');
        yield* keyboard('{ >3}');
        yield* expectStatus('Reports', 'takes pan');
        yield* keyboard('{Shift}{/ }');
        yield* expectStatus('Reports', 'takes pan, leaves pan');
        assert.deepStrictEqual(
            pressed()
                .filter(({ key }) => key === ' ')
                .map(({ defaultPrevented }) => defaultPrevented),
            [true, true, true],
        );
        yield* keyboard('{Alt>}');
        yield* expectStatus('Reports', 'takes pan, leaves pan, takes measure');
        globalThis.dispatchEvent(new Event('blur'));
        yield* expectStatus('Reports', 'takes pan, leaves pan, takes measure, leaves measure');
        yield* keyboard('{/Alt}{Control>}{Alt}{/Control}');
        yield* Effect.promise(() => userEvent.click(title));
        yield* keyboard(' ');
        yield* Effect.promise(() => expect.element(title).toHaveValue(' '));
        yield* expectStatus('Reports', 'takes pan, leaves pan, takes measure, leaves measure');
    }),
);

it.live(
    'takes every repeat of a held chord from the browser, and runs it once',
    Effect.fnUntraced(function* () {
        const { pressShortcut, recordEvents, expectStatus } = yield* open;
        const held = yield* recordEvents('keydown');
        yield* pressShortcut('{s>4/}');
        yield* expectStatus('Reports', 'save');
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
        const { pressShortcut, recordEvents, expectStatus } = yield* open;
        const held = yield* recordEvents('keydown');
        yield* Effect.promise(() => userEvent.fill(title, 'Section'));
        yield* pressShortcut('a');
        yield* Effect.sync(() => title.element().blur());
        yield* pressShortcut('a');
        yield* expectStatus('Reports', 'all');
        assert.deepStrictEqual(
            held()
                .filter(({ key }) => key === 'a')
                .map(({ defaultPrevented }) => defaultPrevented),
            [false, true],
        );
    }),
);

it.live(
    'hears each press once while its page binds other keys',
    Effect.fnUntraced(function* () {
        yield* openCase(ShortcutsCases.rebinding);
        const missed = yield* pressWhileChanging({ key: { key: 'n', code: 'KeyN' }, button: page.getByRole('button', { name: 'Rebind' }), runs: page.getByRole('status', { name: 'Runs' }), rounds: 6 });
        assert.deepStrictEqual(missed, []);
    }),
);
