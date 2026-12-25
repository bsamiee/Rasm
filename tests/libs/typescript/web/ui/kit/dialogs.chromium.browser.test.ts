import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { type Locator, page, userEvent } from 'vitest/browser';
import { DialogCases } from '#/kit/dialogs.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const layers = page.getByTestId('layers');

const viewport = page.getByTestId('viewport');

const readSwipeMovement = (axis: 'x' | 'y') => Number.parseFloat(getComputedStyle(layers.element()).getPropertyValue(`--drawer-swipe-movement-${axis}`));

const enters = (locator: Locator) => Effect.promise(() => expect.poll(() => locator.element().contains(document.activeElement)).toBe(true));

const openDrawer = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    yield* openCase(state);
    yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Open layers' })));
    yield* enters(layers);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps a dialog open under a finger that slides over its backdrop, and closes it on a tap that presses nothing behind',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openCase(DialogCases.modal);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(page.getByRole('button', { name: 'Save' }));
        const finger = DeviceInput.touch(page.getByTestId('backdrop'));
        yield* finger.swipe({ x: 0, y: -90 });
        yield* expectStatus('Reports', '');
        yield* finger.tap;
        yield* expectStatus('Reports', 'outside-press');
        yield* expectFocus(page.getByRole('button', { name: 'Export' }));
        yield* expectStatus('Reports', 'outside-press');
    }),
);

it.live.each([
    { content: 'a list at its top', state: DialogCases.list, on: 'list', axis: 'y', travel: { x: 0, y: 60 } },
    { content: 'a right-to-left strip at its start', state: DialogCases.strip, on: 'strip', axis: 'x', travel: { x: -60, y: 0 } },
] as const)('moves a drawer by all of a swipe on $content', ({ state, on, axis, travel }) =>
    Effect.gen(function* () {
        yield* openDrawer(state);
        const finger = DeviceInput.touch(page.getByTestId(on));
        yield* finger.press;
        yield* finger.move(travel);
        yield* Effect.promise(() => expect.poll(() => readSwipeMovement(axis)).toBeCloseTo(travel[axis], 0));
        yield* finger.release;
    }),
);

it.live(
    'scrolls a drawer taller than the window back up under a finger',
    Effect.fnUntraced(function* () {
        yield* openDrawer(DialogCases.tall);
        viewport.element().scrollTop = 500;
        yield* DeviceInput.touch(layers).swipe({ x: 0, y: 90 });
        yield* Effect.promise(() => expect.poll(() => viewport.element().scrollTop).toBeLessThan(500));
        assert.strictEqual(readSwipeMovement('y'), 0);
    }),
);
