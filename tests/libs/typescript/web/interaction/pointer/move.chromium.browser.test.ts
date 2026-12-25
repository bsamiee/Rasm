import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Stream } from 'effect';
import { page } from 'vitest/browser';
import { MoveCases } from '#/pointer/move.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const settled = Stream.runHead(Stream.fromEventListener(document, 'scrollend'));

const finger = DeviceInput.touch(page.getByTestId('board'));

const scroll = Effect.all([finger.press, finger.travel({ x: 0, y: -90 }), Effect.sleep('100 millis'), finger.release], { discard: true });

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { finger: 'moving across the axis of every pointer', state: MoveCases.inline },
    { finger: 'moving across the axis of a finger alone', state: MoveCases.touchInline },
    { finger: 'that moves at once, where a drag asks it to rest', state: MoveCases.held },
])('leaves a finger $finger to the page', ({ state }) =>
    Effect.gen(function* () {
        const { reads } = yield* openCase(state);
        yield* Effect.all([settled, scroll], { concurrency: 'unbounded' });

        assert.isAbove(window.scrollY, 0);
        yield* reads('Reports', '');
    }),
);

it.live.each([
    { finger: 'along the axis of every pointer', state: MoveCases.inline, offset: { x: 120, y: 0 }, rested: 0 },
    { finger: 'along the axis of a finger alone', state: MoveCases.touchInline, offset: { x: 120, y: 0 }, rested: 0 },
    { finger: 'that rested first', state: MoveCases.held, offset: { x: 0, y: -60 }, rested: '300 millis' },
] as const)('drags with a finger $finger and keeps the page still', ({ state, offset, rested }) =>
    Effect.gen(function* () {
        const { reads } = yield* openCase(state);
        yield* finger.swipe(offset, rested);

        yield* reads('Reports', new RegExp(`^from .* to ${offset.x},${offset.y}$`, 'v'));
        assert.strictEqual(window.scrollY, 0);
    }),
);
