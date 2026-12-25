import { chart } from '@rasm/web-charts/chart';
import { packedScale } from '@rasm/web-charts/packed-scale';
import { barX, barY } from '@tanstack/charts/bar';
import { group } from '@tanstack/charts/group';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { defineChart } from '@tanstack/charts/scene';
import { scaleLog } from 'd3-scale';
import { Array, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { bars } from '#/fixtures/bars.browser';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Bars = Schema.Struct({ rows: Schema.Array(Schema.Struct({ city: Schema.String, year: Schema.String, value: Schema.Finite })), scale: Schema.Literals(['linear', 'logarithmic']), limits: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])), grouped: Schema.Boolean });

// --- [FIXTURES] ------------------------------------------------------------------------

const category = () => scaleBand<string>().padding(0.2);

const shared = { color: 'year', radius: { end: 16 }, key: ({ city, year }: (typeof Bars.Type)['rows'][number]) => `${city} ${year}` } as const;

const BarsChart = chart({
    name: 'BarsChart',
    data: Bars,
    definition: ({ rows, scale, limits, grouped }) => {
        const linear = limits === undefined ? scaleLinear : scaleLinear().domain(limits);
        return defineChart({ marks: [barY(rows, { ...shared, x: 'city', y: 'value', ...(grouped && { layout: group({ scale: () => packedScale({ gap: 6, maximum: 30 }) }) }) })], scales: { x: { scale: category }, y: { scale: scale === 'linear' ? linear : scaleLog, axis: { ticks: { count: 4 } } } }, focus: 'group-x' });
    },
});

const LyingBarsChart = chart({ name: 'LyingBarsChart', data: Bars, definition: ({ rows }) => defineChart({ marks: [barX(rows, { ...shared, y: 'city', x: 'value' })], scales: { y: { scale: category }, x: { scale: scaleLinear } }, focus: 'group-y' }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const BarsCases = {
    ...Case.make(examplePage('LyingBars', Bars, LyingBarsChart), { lying: { props: { data: bars({ Bern: [60, 1], Kyoto: [-50, -1] }), label: 'Change' } } }),
    ...Case.make(examplePage('Bars', Bars, BarsChart), {
        logarithmic: { props: { data: bars({ Bern: [3], Kyoto: [40], Lagos: [900], Quito: [12_000] }, { scale: 'logarithmic' }), label: 'Requests' } },
        cut: { props: { data: bars({ Bern: [80], Kyoto: [60], Lagos: [40], Quito: [130] }, { limits: [50, 100] }), label: 'Share' } },
        thin: { props: { data: bars({ Bern: [60, 1], Kyoto: [-50, -1] }), label: 'Change' } },
        single: { props: { data: bars({ Bern: [20], Kyoto: [100] }, { limits: [0, 100] }), label: 'Share' } },
        stacked: { props: { data: bars(Object.fromEntries(Array.makeBy(12, (index) => [`${index}`, [10 + index, 30 - index, 12]]))), label: 'Change', switches: true } },
        grouped: { props: { data: bars({ Bern: [60, 40, 20], Kyoto: [50, 30, 10] }, { grouped: true }), label: 'Change' } },
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BarsCases };
