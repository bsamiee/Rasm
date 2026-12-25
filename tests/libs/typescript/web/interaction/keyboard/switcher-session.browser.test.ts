import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { SwitcherSessionCases } from '#/keyboard/switcher-session.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = openCase(SwitcherSessionCases.sheets);

const note = page.getByRole('textbox', { name: 'Note' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'steps while Alt is down and opens the sheet it stands on when Alt is let go',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* open;
        yield* keyboard('{Alt>}q');
        yield* expectStatus('Session', 'Holding');
        yield* keyboard('q');
        yield* Effect.promise(() => expect.element(page.getByText('Elevation')).toHaveAttribute('aria-current', 'true'));
        yield* keyboard('{/Alt}');
        yield* expectStatus('Open sheet', 'Elevation');
        yield* expectStatus('Session', 'Committed');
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
        const { keyboard, expectStatus } = yield* open;
        yield* keyboard('{Alt>}q');
        yield* expectStatus('Session', 'Holding');
        yield* Effect.sync(() => note.element().focus());
        yield* keyboard(`${typed}z`);
        yield* expectStatus('Session', `Latched ${query}`);
        yield* keyboard('{/Alt}');
        yield* expectStatus('Open sheet', 'Plan');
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
        const { keyboard, mod, expectStatus } = yield* open;
        const symbols: Readonly<Record<string, string>> = mod === 'Meta' ? { KeyB: '∫', KeyF: 'ƒ' } : {};
        yield* keyboard('{Alt>}q');
        yield* expectStatus('Session', 'Holding');
        yield* Effect.forEach(layout, ([code, letters]) => Effect.sync(() => document.body.dispatchEvent(new KeyboardEvent('keydown', { key: symbols[code] ?? letters, code, altKey: true, bubbles: true, cancelable: true }))));
        yield* expectStatus('Session', 'Latched لاب');
        yield* keyboard('{/Alt}');
    }),
);

it.live(
    'leaves a letter to the field the moment Alt goes up, before the session has drawn its release',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* open;
        yield* keyboard('{Alt>}q');
        yield* expectStatus('Session', 'Holding');
        yield* keyboard('d');
        yield* expectStatus('Session', 'Latched d');
        const isLeft = yield* Effect.sync(() => {
            const field = note.element();
            field.dispatchEvent(new KeyboardEvent('keyup', { key: 'Alt', code: 'AltLeft', bubbles: true }));
            return field.dispatchEvent(new KeyboardEvent('keydown', { key: 'ą', code: 'KeyA', altKey: true, bubbles: true, cancelable: true }));
        });
        yield* keyboard('{/Alt}');

        expect(isLeft).toBe(true);
    }),
);

it.live(
    'opens the sheet once the pointer shows Alt is up, where its release never arrived',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus } = yield* open;
        yield* keyboard('{Alt>}q');
        yield* expectStatus('Session', 'Holding');
        yield* Effect.sync(() => globalThis.addEventListener('keyup', (event) => event.stopImmediatePropagation(), { capture: true, once: true }));
        yield* pointer({ coords: { x: 300, y: 300 } });
        yield* expectStatus('Session', 'Holding');
        yield* keyboard('{/Alt}');
        yield* expectStatus('Session', 'Holding');
        yield* pointer({ coords: { x: 320, y: 300 } });
        yield* expectStatus('Open sheet', 'Section');
    }),
);

it.live(
    'opens the next sheet at a tap so quick that Alt is up before the next task',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* open;
        const press = (type: string, init: KeyboardEventInit) => document.body.dispatchEvent(new KeyboardEvent(type, { ...init, bubbles: true, cancelable: true, composed: true }));
        press('keydown', { key: 'Alt', code: 'AltLeft', altKey: true });
        press('keydown', { key: 'q', code: 'KeyQ', altKey: true });
        press('keyup', { key: 'q', code: 'KeyQ', altKey: true });
        press('keyup', { key: 'Alt', code: 'AltLeft' });
        yield* expectStatus('Session', 'Committed');
        yield* expectStatus('Open sheet', 'Section');
    }),
);
