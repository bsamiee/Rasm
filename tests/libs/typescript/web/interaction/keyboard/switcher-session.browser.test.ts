import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { getHotkeyManager } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page } from 'vitest/browser';
import { SwitcherSessionCases } from '#/keyboard/switcher-session.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.tap(openCase(SwitcherSessionCases.sheets), () => Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 1)));

const note = page.getByRole('textbox', { name: 'Note' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'steps while Alt is down and opens the sheet it stands on when Alt is let go',
    Effect.fnUntraced(function* () {
        const { keys, reads } = yield* open;
        yield* keys('{Alt>}q');
        yield* reads('Session', 'Holding');
        yield* keys('q');
        yield* Effect.promise(() => expect.element(page.getByText('Elevation')).toHaveAttribute('aria-current', 'true'));
        yield* keys('{/Alt}');
        yield* reads('Open sheet', 'Elevation');
        yield* reads('Session', 'Committed');
    }),
);

it.live.each([
    { typed: 'det', by: 'letters', query: 'detz' },
    { typed: '7', by: 'a digit', query: '7z' },
    { typed: 'D', by: 'a capital', query: 'dz' },
    { typed: ' ', by: 'a space', query: 'z' },
    { typed: '{Control>}l{/Control}', by: 'a letter with Control', query: 'z' },
    { typed: '{F2}', by: 'a key that types nothing', query: 'z' },
])('searches for "$query" after $by and a z typed while Alt is down, and keeps them out of the field in focus', ({ typed, query }) =>
    Effect.gen(function* () {
        const { keys, reads } = yield* open;
        yield* keys('{Alt>}q');
        yield* reads('Session', 'Holding');
        yield* Effect.sync(() => note.element().focus());
        yield* keys(`${typed}z`);
        yield* reads('Session', `Latched ${query}`);
        yield* keys('{/Alt}');
        yield* reads('Open sheet', 'Plan');
        yield* Effect.promise(() => expect.element(note).toHaveValue(''));
    }),
);

it.live(
    'searches in the letters of an Arabic layout, two of them from one key, where Option types a symbol on a Mac',
    Effect.fnUntraced(function* () {
        const layout = new Map([
            ['KeyB', 'لا'],
            ['KeyF', 'ب'],
        ]);
        yield* Effect.acquireRelease(
            Effect.sync(() => Object.defineProperty(navigator, 'keyboard', { configurable: true, value: { getLayoutMap: () => Promise.resolve(layout) } })),
            () => Effect.sync(() => Reflect.deleteProperty(navigator, 'keyboard')),
        );
        const { keys, mod, reads } = yield* open;
        const symbols: Readonly<Record<string, string>> = mod === 'Meta' ? { KeyB: '∫', KeyF: 'ƒ' } : {};
        yield* keys('{Alt>}q');
        yield* reads('Session', 'Holding');
        yield* Effect.forEach(layout, ([code, letters]) => Effect.sync(() => document.body.dispatchEvent(new KeyboardEvent('keydown', { key: symbols[code] ?? letters, code, altKey: true, bubbles: true, cancelable: true }))));
        yield* reads('Session', 'Latched لاب');
        yield* keys('{/Alt}');
    }),
);

it.live(
    'opens the sheet once the pointer shows Alt is up, where its release never arrived',
    Effect.fnUntraced(function* () {
        const { keys, point, reads } = yield* open;
        yield* keys('{Alt>}q');
        yield* reads('Session', 'Holding');
        yield* Effect.sync(() => globalThis.addEventListener('keyup', (event) => event.stopImmediatePropagation(), { capture: true, once: true }));
        yield* point({ coords: { x: 300, y: 300 } });
        yield* reads('Session', 'Holding');
        yield* keys('{/Alt}');
        yield* reads('Session', 'Holding');
        yield* point({ coords: { x: 320, y: 300 } });
        yield* reads('Open sheet', 'Section');
    }),
);
