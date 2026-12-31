import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, Stream } from 'effect';
import { page } from 'vitest/browser';
import { PanZoomCases } from '#/gestures/pan-zoom.cases';

// --- [VALUES] --------------------------------------------------------------------------

const finger = DeviceInput.touch(page.getByRole('application', { name: 'Sheet' }));

const settled = Stream.runHead(Stream.fromEventListener(document, 'scrollend'));

// --- [FIXTURES] ------------------------------------------------------------------------

const committed = (count: string) => Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent(count));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'leaves the page to a finger over a sheet the mouse alone pans',
    Effect.fnUntraced(function* () {
        yield* openCase(PanZoomCases.mouse, { style: 'padding-block-end: 2000px' });
        yield* Effect.all([settled, finger.swipe({ x: 0, y: -90 })], { concurrency: 'unbounded' });

        assert.isAbove(window.scrollY, 0);
        yield* committed('0');
    }),
);

it.live(
    'pans under a finger it takes, and holds the page still',
    Effect.fnUntraced(function* () {
        yield* openCase(PanZoomCases.moving, { style: 'padding-block-end: 2000px' });
        yield* finger.swipe({ x: 0, y: -90 });

        yield* committed('1');
        assert.strictEqual(window.scrollY, 0);
    }),
);
