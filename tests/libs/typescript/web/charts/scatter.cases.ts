import { Chart } from '@rasm/web-charts/chart';
import { withSymbol } from '@rasm/web-charts/with-symbol';
import { dot } from '@tanstack/charts/dot';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { defineChart } from '@tanstack/charts/scene';
import { symbolDiamond } from 'd3-shape';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page';
import { samples } from '#/fixtures/samples';

// --- [TYPES] ---------------------------------------------------------------------------

const Samples = Schema.Struct({ rows: Schema.Array(Schema.Struct({ load: Schema.Finite, latency: Schema.Finite, region: Schema.String })), window: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])) });

// --- [FIXTURES] ------------------------------------------------------------------------

const ScatterChart = Chart.of({
    name: 'ScatterChart',
    data: Samples,
    definition: ({ rows, window }, { theme }) =>
        defineChart({
            margin: { left: 56, right: 16 },
            marks: [withSymbol(dot(rows, { x: 'load', y: 'latency', color: 'region', r: 4, stroke: theme.background }), (point) => (point?.datum.region === 'West' ? symbolDiamond : undefined))],
            scales: { x: { scale: scaleLinear, nice: true, ...(window !== undefined && { viewport: { domain: window } }), axis: { label: 'Load' } }, y: { scale: scaleLinear, nice: true, grid: true, axis: { label: 'Latency' } } },
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScatterCases = Case.make(
    examplePage('Scatter', Samples, ScatterChart, (data, { x = [0, 100] }) => ({ ...data, window: [Number(x[0]), Number(x[1])] as const })),
    {
        symbols: { props: { data: { rows: samples(60) }, label: 'Latency by load' } },
        canvas: { props: { data: { rows: samples(3000) }, label: 'Latency by load' } },
        fewOnCanvas: { props: { data: { rows: samples(12) }, label: 'Latency by load', budget: 5 } },
        few: { props: { data: { rows: samples(12) }, label: 'Latency by load' } },
        persian: { props: { data: { rows: samples(60) }, label: 'تأخیر بر حسب بار', locale: new Intl.Locale('fa') } },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScatterCases };
