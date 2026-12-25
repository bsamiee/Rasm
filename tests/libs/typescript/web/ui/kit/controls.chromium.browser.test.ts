import { assert, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Stream } from 'effect';
import { page } from 'vitest/browser';
import { ControlsCases } from '#/kit/controls.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const scrollEnd = Stream.runHead(Stream.fromEventListener(document, 'scrollend'));

const finger = DeviceInput.touch(page.getByTestId('opacity'));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps the value of a slider under a finger that scrolls the page',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ControlsCases.opacity);
        yield* Effect.all([scrollEnd, finger.swipe({ x: 0, y: -90 })], { concurrency: 'unbounded' });
        assert.isAbove(window.scrollY, 0);
        yield* expectStatus('Value', '40');
        yield* expectStatus('Reports', '');
    }),
);

it.live(
    'follows a finger along a slider to where it lifts',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(ControlsCases.opacity);
        yield* finger.swipe({ x: 100, y: 0 });
        yield* expectStatus('Value', '75');
        yield* expectStatus('Reports', '75');
    }),
);

it.live(
    'counts every pixel of a slow drag over a number',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(ControlsCases.count);
        const toPoint = coordsIn(page.getByTestId('scrub'));
        yield* pointer({ ...toPoint(10, 10), keys: '[MouseLeft>]' }, ...Array.makeBy(20, (step) => toPoint(11 + step, 10)), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', '20');
    }),
);

it.live(
    'takes a drag over a number back at Escape and saves nothing',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, coordsIn } = yield* openCase(ControlsCases.count);
        const toPoint = coordsIn(page.getByTestId('scrub'));
        yield* pointer({ ...toPoint(40, 20), keys: '[MouseLeft>]' }, toPoint(80, 20));
        yield* expectStatus('Value', '40');
        yield* keyboard('{Escape}');
        yield* expectStatus('Value', '0');
        yield* pointer(toPoint(90, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Value', '0');
        yield* expectStatus('Reports', '');
    }),
);
