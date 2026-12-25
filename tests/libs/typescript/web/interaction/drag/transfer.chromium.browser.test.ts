import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { TransferCases } from '#/drag/transfer.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'lifts a card under a finger that rests, and scrolls the list under one that does not',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(TransferCases.long);
        const finger = DeviceInput.touch(page.getByText('R4', { exact: true }));
        yield* finger.swipe({ x: 0, y: -80 });
        yield* reads('Reports', '');
        assert.isAbove(page.getByRole('list', { name: 'Review' }).element().scrollTop, 20);
        yield* DeviceInput.touch(page.getByText('Plan', { exact: true })).swipe({ x: 196, y: 40 }, '400 millis');
        yield* reads('Reports', /^pointer lifts Plan \| move to Review\/R\d+$/v);
    }),
);
