import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { drawChart } from '#/fixtures/drawn-chart.browser';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reads a chart along a finger that moves across it',
    Effect.fnUntraced(function* () {
        const { middle, surface, tooltips } = yield* drawChart(StackedBarCases.sales);
        const finger = DeviceInput.touch(page.elementLocator(surface));
        yield* finger.press;
        yield* finger.travel({ x: middle('Mar') - surface.clientWidth / 2, y: 0 });
        yield* Effect.promise(() => vi.waitFor(() => assert.deepStrictEqual(tooltips(), ['Mar | Desktop €5,800 | Mobile €4,900 | Partner €4,000'])));
        yield* finger.release;
        yield* Effect.promise(() => vi.waitFor(() => assert.deepStrictEqual(tooltips(), [null])));
    }),
);
