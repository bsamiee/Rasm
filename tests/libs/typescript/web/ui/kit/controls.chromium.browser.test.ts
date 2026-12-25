import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, Stream } from 'effect';
import { page } from 'vitest/browser';
import { ControlsCases } from '#/kit/controls.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const settled = Stream.runHead(Stream.fromEventListener(document, 'scrollend'));

const finger = DeviceInput.touch(page.getByTestId('opacity'));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'keeps the value of a slider under a finger that scrolls the page',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(ControlsCases.opacity);
        yield* Effect.all([settled, finger.swipe({ x: 0, y: -90 })], { concurrency: 'unbounded' });
        assert.isAbove(window.scrollY, 0);
        yield* reads('Value', '40');
        yield* reads('Reports', '');
    }),
);

it.live(
    'follows a finger along a slider to where it lifts',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(ControlsCases.opacity);
        yield* finger.swipe({ x: 100, y: 0 });
        yield* reads('Value', '75');
        yield* reads('Reports', '75');
    }),
);

it.live(
    'counts every pixel of a slow drag over a number',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(ControlsCases.count);
        const at = within(page.getByTestId('scrub'));
        yield* point({ ...at(10, 10), keys: '[MouseLeft>]' }, ...Array.makeBy(20, (step) => at(11 + step, 10)), { keys: '[/MouseLeft]' });
        yield* reads('Reports', '20');
    }),
);

it.live(
    'takes a drag over a number back at Escape and saves nothing',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openCase(ControlsCases.count);
        const at = within(page.getByTestId('scrub'));
        yield* point({ ...at(40, 20), keys: '[MouseLeft>]' }, at(80, 20));
        yield* reads('Value', '40');
        yield* keys('{Escape}');
        yield* reads('Value', '0');
        yield* point(at(90, 20), { keys: '[/MouseLeft]' });
        yield* reads('Value', '0');
        yield* reads('Reports', '');
    }),
);

it.live(
    'opens no menu from a button that is refused, however it is pressed, and lets the arrow keys pass it',
    Effect.fnUntraced(function* () {
        const { focused, keys, point, within } = yield* openCase(ControlsCases.refused);
        const edit = page.getByRole('button', { name: 'Edit' });
        yield* Effect.sync(() => edit.element().focus());
        yield* point({ ...within(edit)(10, 10), keys: '[MouseLeft]' });
        yield* keys('{Enter}{ArrowDown}{ArrowRight}');
        yield* focused(page.getByRole('button', { name: 'Print' }));
        yield* Effect.promise(() => expect.element(edit).toHaveAttribute('aria-expanded', 'false'));
    }),
);
