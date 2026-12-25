import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Number, Stream } from 'effect';
import { page } from 'vitest/browser';
import { MoveCases } from '#/pointer/move.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const settled = Stream.runHead(Stream.fromEventListener(document, 'scrollend'));

const finger = DeviceInput.touch(page.getByTestId('board'));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'leaves a finger moving across its axis to the page, and drags along it',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(MoveCases.inline);
        yield* Effect.all([settled, finger.swipe({ x: 0, y: -90 })], { concurrency: 'unbounded' });
        assert.isAbove(window.scrollY, 0);
        yield* reads('Reports', '');
        yield* Effect.sleep('200 millis');
        const scrolled = window.scrollY;
        yield* finger.swipe({ x: 120, y: 0 });

        yield* reads('Reports', /^from .* to 120,0$/v);
        assert.isBelow(Number.max(window.scrollY - scrolled, scrolled - window.scrollY), 1);
    }),
);

it.live(
    'scrolls under a finger that moves at once, and drags under one that rested first',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(MoveCases.held);
        yield* Effect.all([settled, finger.swipe({ x: 0, y: -90 })], { concurrency: 'unbounded' });
        assert.isAbove(window.scrollY, 0);
        yield* reads('Reports', '');
        yield* Effect.sleep('200 millis');
        const scrolled = window.scrollY;
        yield* finger.swipe({ x: 0, y: -60 }, '300 millis');

        yield* reads('Reports', /^from .* to 0,-60$/v);
        assert.strictEqual(window.scrollY, scrolled);
    }),
);
