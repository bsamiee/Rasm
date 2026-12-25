import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { HapticCases } from '#/feedback/haptic.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    {
        state: 'every' as const,
        taps: [
            [30, 10],
            [30, 10],
        ],
    },
    { state: 'rare' as const, taps: [[10]] },
])('taps a phone $state time a hand passes a stop, and never once it is muted', ({ state, taps }) =>
    Effect.gen(function* () {
        const device = vi.spyOn(navigator, 'vibrate').mockReturnValue(true);
        yield* openCase(HapticCases[state]);
        const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));
        yield* press('Step');
        yield* press('Step');
        yield* press('Mute');
        yield* press('Step');
        assert.deepStrictEqual(device.mock.calls.flat(), taps);
    }),
);
