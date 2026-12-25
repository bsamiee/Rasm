import { Chart } from '@rasm/web-charts/chart';
import { ChartTheme } from '@rasm/web-charts/theme';
import { areaY } from '@tanstack/charts/area';
import { crosshair } from '@tanstack/charts/crosshair';
import { d3Curve } from '@tanstack/charts/d3/shape';
import { lineY } from '@tanstack/charts/line';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defineChart } from '@tanstack/charts/scene';
import { curveMonotoneX } from 'd3-shape';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page';
import { quotes } from '#/fixtures/quotes';

// --- [TYPES] ---------------------------------------------------------------------------

const Quotes = Schema.Struct({ quotes: Schema.Array(Schema.Struct({ at: Schema.Date, price: Schema.Finite, market: Schema.String })), seconds: Schema.Finite });

// --- [FIXTURES] ------------------------------------------------------------------------

const curve = d3Curve(curveMonotoneX);

const LiveLineChart = Chart.live({
    name: 'LiveLineChart',
    recede: true,
    data: Quotes,
    track: ({ quotes: rows, seconds }) => ({ rows, x: 'at', y: 'price', series: 'market', window: { seconds } }),
    definition: (_quotes, { theme }, { x, y, rows }) =>
        defineChart({
            marks: [areaY(rows, { x: 'at', y: 'price', y1: y[0], z: 'market', color: 'market', fill: 'url(#fade)', curve }), lineY(rows, { x: 'at', y: 'price', z: 'market', color: 'market', curve }), crosshair({ y: false, marker: true })],
            gradients: [
                {
                    id: 'fade',
                    x1: 0,
                    y1: 0,
                    x2: 0,
                    y2: 1,
                    stops: [
                        { offset: 0, color: theme.categorical[0] ?? theme.foreground, opacity: 0.2 },
                        { offset: 1, color: theme.categorical[0] ?? theme.foreground, opacity: 0 },
                    ],
                },
            ],
            scales: { x: { scale: scaleUtc().domain(x), axis: { ticks: { count: 5 } } }, y: { scale: scaleLinear().domain(y), grid: true, axis: { line: false } } },
            margin: { left: 48, right: 72 },
            clip: true,
            focus: 'group-x',
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const LiveLineCases = Case.make(examplePage('LiveLine', Quotes, LiveLineChart), {
    running: { props: { data: { quotes: quotes('London', 104), seconds: 60 }, label: 'Price' } },
    paused: { props: { data: { quotes: quotes('London', 104), seconds: 60 }, label: 'Price', paused: true } },
    dashed: { props: { data: { quotes: [...quotes('London', 104), ...quotes('Tokyo', 98)], seconds: 60 }, label: 'Price by market', theme: ChartTheme.make({ dashes: ['', '6 3'] }), paused: true } },
    persian: { props: { data: { quotes: quotes('تهران', 104), seconds: 60 }, label: 'قیمت', locale: new Intl.Locale('fa'), paused: true } },
    empty: { props: { data: { quotes: [], seconds: 60 }, label: 'Price' } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { LiveLineCases };
