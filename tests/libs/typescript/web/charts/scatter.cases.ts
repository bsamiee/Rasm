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

const Samples = Schema.Struct({ rows: Schema.Array(Schema.Struct({ load: Schema.Finite, latency: Schema.Finite, region: Schema.String })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const ScatterChart = chart({
    name: 'ScatterChart',
    data: Samples,
    definition: ({ rows }, { theme }) =>
        cartesian([withDots(dot(rows, { x: 'load', y: 'latency', color: 'region', r: 4, stroke: theme.background }), { symbol: (point) => (point?.datum.region === 'West' ? symbolDiamond : undefined) })], {
            margin: { left: 56, right: 16 },
            scales: { x: { axis: { label: 'Load' } }, y: { axis: { label: 'Latency' } } },
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScatterCases = Case.make(examplePage('Scatter', Samples, ScatterChart), {
    symbols: { props: { data: { rows: samples(60) }, label: 'Latency by load', zoom: 'x' as const } },
    stepped: { props: { data: { rows: samples(60) }, label: 'Latency by load', zoom: 'x' as const, step: 2 } },
    canvas: { props: { data: { rows: samples(3000) }, label: 'Latency by load' } },
    fewOnCanvas: { props: { data: { rows: samples(12) }, label: 'Latency by load', markBudget: 5 } },
    zoomed: { props: { data: { rows: [{ load: 40, latency: 50, region: 'East' }, ...samples(3000)] }, label: 'Latency by load', window: { x: [40, 60] as const } } },
    few: { props: { data: { rows: samples(12) }, label: 'Latency by load' } },
    persian: { props: { data: { rows: samples(60) }, label: 'تأخیر بر حسب بار', locale: new Intl.Locale('fa') } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScatterCases };
