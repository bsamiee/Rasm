import { it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { getHotkeyManager } from '@tanstack/hotkeys';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { ShortcutsCases } from '#/keyboard/shortcuts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = Effect.tap(openCase(ShortcutsCases.page), () => Effect.promise(() => vi.waitUntil(() => getHotkeyManager().getRegistrationCount() === 8)));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { key: 'K', by: 'Caps Lock' },
    { key: 'л', by: 'a Cyrillic layout' },
    { key: 'κ', by: 'a Greek layout' },
])('finds Ctrl with K under $by', ({ key }) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* open;
        yield* DeviceInput.pressKey({ key, code: 'KeyK', modifiers: ['Control'] });
        yield* expectStatus('Reports', 'search');
    }),
);

it.live(
    'leaves the Command key alone away from a Mac',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* open;
        yield* DeviceInput.pressKey({ key: 'k', code: 'KeyK', modifiers: ['Meta'] });
        yield* DeviceInput.pressKey({ key: 'k', code: 'KeyK', modifiers: ['Control'] });
        yield* expectStatus('Reports', 'search');
    }),
);
