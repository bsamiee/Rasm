import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reads a chart along a finger that moves across it',
    Effect.fnUntraced(function* () {
        const { middle, surface, tooltips } = yield* drawChart(StackedBarCases.sales);
        const finger = DeviceInput.touch(page.elementLocator(surface));
        yield* finger.press;
        yield* finger.move({ x: middle('Mar') - surface.clientWidth / 2, y: 0 });
        yield* Effect.promise(() => vi.waitFor(() => assert.deepStrictEqual(tooltips(), ['Mar | Desktop €5,800 | Mobile €4,900 | Partner €4,000'])));
        yield* finger.release;
        yield* Effect.promise(() => vi.waitFor(() => assert.deepStrictEqual(tooltips(), [null])));
    }),
);

it.live(
    'stretches a brushed range by a finger beside its edge, where a mouse begins a new one',
    Effect.fnUntraced(function* () {
        const { container, drag, middle, reported, surface } = yield* drawChart(StackedBarCases.brushed);
        const { left, top } = surface.getBoundingClientRect();
        const readRange = () => {
            const range = container.querySelector('[part~=Chart-selection]')?.getBoundingClientRect() ?? new DOMRect();
            return { start: range.left - left, end: range.right - left };
        };
        yield* drag(middle('Jan'), middle('Feb'), 60);
        yield* drag(readRange().end + 16, middle('Apr'), 60);
        assert.strictEqual(reported(), 'Brushed Mar to Apr');

        yield* drag(middle('Jan'), middle('Feb'), 60);
        const beside = readRange().end + 16;
        const spot = yield* attachElement('div');
        spot.style.cssText = `position: fixed; inline-size: 0; left: ${left + beside}px; top: ${top + 60}px; pointer-events: none`;
        yield* DeviceInput.touch(page.elementLocator(spot)).swipe({ x: middle('Apr') - beside, y: 0 });

        yield* Effect.promise(() => vi.waitFor(() => assert.isAbove(readRange().end, middle('Apr'))));
        assert.isBelow(readRange().start, middle('Jan'));
    }),
);
