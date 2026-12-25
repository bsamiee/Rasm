import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect, Struct } from 'effect';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { HeroCases } from '#/collections/hero.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const findTab = (number: number) => page.getByRole('option', { name: `Tab ${number}`, exact: true });

const measureTab = (number: number) => findTab(number).element().getBoundingClientRect();

const waitForLayout = Effect.andThen(
    Effect.promise(() => vi.waitUntil(() => page.getByRole('option').elements().length !== 7, { timeout: 5000 })),
    animationsOf(document.documentElement).settle,
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Struct.keys(HeroCases))(
    'has no accessibility finding for %s',
    Effect.fnUntraced(function* (name) {
        const { container } = yield* openCase(HeroCases[name]);
        yield* waitForLayout;

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect(
    'shows the items that fit, counts the others, and moves to them on a press',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(HeroCases.first);
        const next = page.getByRole('button', { name: '16 next items' });

        yield* Effect.promise(() => expect.element(next).toBeVisible());

        expect(page.getByRole('button', { name: 'previous item', exact: false }).query()).toBeNull();

        yield* waitForLayout;

        expect(measureTab(2).width / measureTab(1).width).toBeCloseTo(0.8, 2);

        yield* Effect.promise(() => userEvent.click(next));
        yield* expectFocus(findTab(5));
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: '2 previous items' })).toBeVisible());
        yield* Effect.promise(() => expect.element(findTab(1)).not.toBeInTheDocument());
    }),
);

it.effect.each([
    { name: 'first', key: 'ArrowRight', edge: 'left' },
    { name: 'persian', key: 'ArrowLeft', edge: 'right' },
] as const)(
    'orders $name from its $edge edge, and follows $key past the last item in sight',

    Effect.fnUntraced(function* ({ name, key, edge }) {
        const { expectFocus, keyboard } = yield* openCase(HeroCases[name]);
        yield* waitForLayout;
        const edges = [1, 2, 3, 4].map((number) => measureTab(number)[edge] * (edge === 'right' ? -1 : 1));

        expect(edges.slice(1).every((position, index) => position > (edges[index] ?? Infinity))).toBe(true);

        yield* Effect.promise(() => userEvent.click(findTab(1)));
        yield* Effect.promise(() => expect.element(page.getByRole('status', { name: 'Opened' })).toHaveTextContent('Tab 1'));
        yield* Effect.forEach([2, 3, 4, 5, 6], (number) => Effect.andThen(keyboard(`{${key}}`), expectFocus(findTab(number))));
    }),
);

it.effect.each([
    { name: 'first', key: 'ArrowRight' },
    { name: 'persian', key: 'ArrowLeft' },
] as const)(
    'follows each press of $key that comes before the page draws again, and End to the last item: $name',
    Effect.fnUntraced(function* ({ name, key }) {
        const { expectFocus, keyboard } = yield* openCase(HeroCases[name]);
        yield* waitForLayout;
        yield* Effect.promise(() => userEvent.click(findTab(1)));
        yield* expectFocus(findTab(1));
        yield* Effect.sync(() => Array.makeBy(5, () => document.activeElement?.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }))));
        yield* expectFocus(findTab(6));
        yield* keyboard('{End}');
        yield* expectFocus(findTab(20));
    }),
);

it.effect(
    'opens the item under a press, and enlarges it once the press ends',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(HeroCases.first);
        yield* waitForLayout;
        yield* Effect.promise(() => userEvent.click(findTab(4)));
        yield* Effect.promise(() => expect.element(page.getByRole('status', { name: 'Opened' })).toHaveTextContent('Tab 4'));
        yield* expectFocus(findTab(4));
        yield* Effect.promise(() => expect.poll(() => measureTab(4).width).toBeCloseTo(160, 0));
    }),
);

it.effect(
    'enlarges the item the page makes current, and leaves focus with the page',
    Effect.fnUntraced(function* () {
        const { expectFocus } = yield* openCase(HeroCases.first);
        yield* waitForLayout;
        const next = page.getByRole('button', { name: 'Next tab' });
        yield* Effect.promise(() => userEvent.click(next));
        yield* Effect.promise(() => expect.poll(() => measureTab(2).width).toBeCloseTo(160, 0));
        yield* expectFocus(next);
    }),
);

it.effect(
    'stacks its items along the block axis',
    Effect.fnUntraced(function* () {
        yield* openCase(HeroCases.vertical, { height: 700 });

        yield* waitForLayout;
        const boxes = page
            .getByRole('option')
            .elements()
            .map((element) => element.getBoundingClientRect());

        expect(boxes.length).toBeGreaterThan(0);
        expect(boxes.slice(1).every(({ top }, index) => top >= (boxes[index]?.bottom ?? Infinity))).toBe(true);
    }),
);
