import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Stream } from 'effect';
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

it.live(
    'scrolls under a finger that swipes beside the rows, and draws a box under one that rested first',
    Effect.fnUntraced(function* () {
        const canvas = page.getByTestId('canvas');
        const { reads } = yield* openCase(DrawingListCases.scrolling);
        const settled = Stream.runHead(Stream.fromEventListener(canvas.element(), 'scrollend'));
        const finger = DeviceInput.touch(canvas);
        const scroll = Effect.all([finger.press, finger.travel({ x: 0, y: -60 }), Effect.sleep('100 millis'), finger.release], { discard: true });
        yield* Effect.all([settled, scroll], { concurrency: 'unbounded' });
        assert.isAbove(canvas.element().scrollTop, 0);
        yield* reads('Reports', '');
        yield* finger.swipe({ x: -150, y: 20 }, '400 millis');
        yield* reads('Reports', /^A-\d{3}/v);
    }),
);
