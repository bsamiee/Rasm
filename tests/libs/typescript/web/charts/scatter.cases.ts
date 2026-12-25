import { cartesian } from '@rasm/web-charts/cartesian';
import { chart } from '@rasm/web-charts/chart';
import { withDots } from '@rasm/web-charts/with-dots';
import { dot } from '@tanstack/charts/dot';
import { symbolDiamond } from 'd3-shape';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';
import { samples } from '#/fixtures/samples.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Samples = Schema.Struct({ rows: Schema.Array(Schema.Struct({ load: Schema.Finite, latency: Schema.Finite, region: Schema.String })), window: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])) });

// --- [FIXTURES] ------------------------------------------------------------------------

const ScatterChart = chart({
    name: 'ScatterChart',
    data: Samples,
    definition: ({ rows, window }, { theme }) =>
        cartesian([withDots(dot(rows, { x: 'load', y: 'latency', color: 'region', r: 4, stroke: theme.background }), { symbol: (point) => (point?.datum.region === 'West' ? symbolDiamond : undefined) })], {
            margin: { left: 56, right: 16 },
            scales: { x: { ...(window !== undefined && { viewport: { domain: window } }), axis: { label: 'Load' } }, y: { axis: { label: 'Latency' } } },
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScatterCases = Case.make(
    examplePage('Scatter', Samples, ScatterChart, (data, { x = [0, 100] }) => ({ ...data, window: [Number(x[0]), Number(x[1])] as const })),
    {
        symbols: { props: { data: { rows: samples(60) }, label: 'Latency by load' } },
        stepped: { props: { data: { rows: samples(60) }, label: 'Latency by load', step: 2 } },
        canvas: { props: { data: { rows: samples(3000) }, label: 'Latency by load' } },
        fewOnCanvas: { props: { data: { rows: samples(12) }, label: 'Latency by load', markBudget: 5 } },
        zoomed: { props: { data: { rows: [{ load: 40, latency: 50, region: 'East' }, ...samples(3000)], window: [40, 60] as const }, label: 'Latency by load' } },
        few: { props: { data: { rows: samples(12) }, label: 'Latency by load' } },
        persian: { props: { data: { rows: samples(60) }, label: 'تأخیر بر حسب بار', locale: new Intl.Locale('fa') } },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScatterCases };
