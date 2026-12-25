import { it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { DrawingListCases } from '#/selection/drawing-list.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'adds each row a finger taps',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(DrawingListCases.short);
        yield* Effect.forEach(['Section', 'Detail'], (name) => DeviceInput.touch(page.getByRole('option', { name })).tap);
        yield* reads('Reports', 'Section Detail');
    }),
);
