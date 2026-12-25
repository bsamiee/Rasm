import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { countLayouts } from '@rasm/testing/web/count-layouts';
import { Array, Effect } from 'effect';
import { BarsCases } from '#/bars.cases';
import { bars } from '#/fixtures/bars.browser';
import { drawChart } from '#/fixtures/drawn-chart.browser';
import { samples } from '#/fixtures/samples.browser';
import { ScatterCases } from '#/scatter.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const fading = Effect.map(drawChart(ScatterCases.symbols), (chart) => ({ ...chart, supply: chart.hold({ rows: samples(50) }) }));

const moving = Effect.map(drawChart(BarsCases.stacked), (chart) => ({ ...chart, supply: chart.hold(bars(Object.fromEntries(Array.makeBy(12, (index) => [`${index + 3}`, [30 - index, 10 + index, 20]])))) }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { change: 'old marks fade into new ones', drawn: fading },
    { change: 'bars move to their new values', drawn: moving },
])(
    'lays the page out in no frame while $change',
    Effect.fnUntraced(function* ({ drawn }) {
        const { container, supply } = yield* drawn;
        const moves = () => container.getAnimations({ subtree: true });
        yield* supply;
        moves().forEach((move) => {
            move.play();
        });
        const layouts = yield* countLayouts(Effect.forEach(moves(), ({ finished }) => Effect.promise(() => finished), { concurrency: 'unbounded', discard: true }));

        assert.isAtMost(layouts, 1);
    }),
);
