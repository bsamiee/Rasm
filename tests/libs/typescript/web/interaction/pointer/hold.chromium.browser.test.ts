import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { HoldCases } from '#/pointer/hold.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'focuses the button a finger holds, with no text selected and no menu',
    Effect.fnUntraced(function* () {
        const { expectFocus, expectStatus } = yield* openCase(HoldCases.once);
        const button = page.getByRole('button', { name: 'Delete sheet' });
        const finger = DeviceInput.touch(button);
        yield* finger.press;
        yield* expectStatus('Reports', 'down held 1');
        yield* expectFocus(button);
        yield* finger.release;
        yield* expectStatus('Reports', 'down held 1 up');

        assert.isTrue(getSelection()?.isCollapsed);
    }),
);
