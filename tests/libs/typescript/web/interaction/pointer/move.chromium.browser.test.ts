import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { MoveCases } from '#/pointer/move.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const finger = DeviceInput.touch(page.getByTestId('board'));

const scroll = Effect.all([finger.press, finger.move({ x: 0, y: -90 }), Effect.sleep('100 millis'), finger.release], { discard: true });

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { finger: 'moving across the axis of every pointer', state: MoveCases.inline },
    { finger: 'moving across the axis of a finger alone', state: MoveCases.touchInline },
    { finger: 'that moves at once, where a drag asks it to rest', state: MoveCases.gripped },
])('leaves a finger $finger to the page', ({ state }) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(state);
        yield* scroll;

        yield* Effect.promise(() => expect.poll(() => window.scrollY).toBeGreaterThan(0));
        yield* expectStatus('Reports', '');
    }),
);

it.live.each([
    { finger: 'along the axis of every pointer', state: MoveCases.inline, offset: { x: 120, y: 0 }, rested: 0 },
    { finger: 'along the axis of a finger alone', state: MoveCases.touchInline, offset: { x: 120, y: 0 }, rested: 0 },
    { finger: 'that rested first', state: MoveCases.held, offset: { x: 0, y: -60 }, rested: '300 millis' },
] as const)('drags with a finger $finger and keeps the page still', ({ state, offset, rested }) =>
    Effect.gen(function* () {
        const { expectStatus } = yield* openCase(state);
        yield* finger.swipe(offset, rested);

        yield* expectStatus('Reports', new RegExp(`^from .* to ${offset.x},${offset.y}$`, 'v'));
        assert.strictEqual(window.scrollY, 0);
    }),
);

it.live(
    'drags at once by the grip of an element that asks a finger to rest elsewhere',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(MoveCases.gripped);
        yield* DeviceInput.touch(page.getByRole('button', { name: 'Rotate sheet' })).swipe({ x: 0, y: 60 });

        yield* expectStatus('Reports', /^from .* to 0,60$/v);
        assert.strictEqual(window.scrollY, 0);
    }),
);
