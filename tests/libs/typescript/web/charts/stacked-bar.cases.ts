import { Chart } from '@rasm/web-charts/chart';
import { ChartTheme } from '@rasm/web-charts/theme';
import { Pattern } from '@rasm/web-effects/pattern';
import { barY } from '@tanstack/charts/bar';
import { crosshair } from '@tanstack/charts/crosshair';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleOrdinal } from '@tanstack/charts/scales/ordinal';
import { defineChart } from '@tanstack/charts/scene';
import { Array, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page';

// --- [TYPES] ---------------------------------------------------------------------------

const Sales = Schema.Array(Schema.Struct({ month: Schema.String, channel: Schema.Literals(['Desktop', 'Mobile', 'Partner']), revenue: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const figures = { Jan: [3200, 1800, 900], Feb: [4100, 2600, 1200], Mar: [5800, 4900, 4000], Apr: [5100, 4300, 2200], May: [6400, 5200, 3100], Jun: [7000, 6100, 3900] };

const rowsOf = (months: readonly string[]) => Object.values(figures).flatMap((amounts, month) => amounts.map((revenue, index) => ({ month: months[month] ?? '', channel: (['Desktop', 'Mobile', 'Partner'] as const)[index] ?? 'Partner', revenue })));

const sales = rowsOf(Object.keys(figures));

const StackedBarChart = Chart.of({
    name: 'StackedBarChart',
    data: Sales,
    definition: (rows, { format, theme }) =>
        defineChart({
            marks: [crosshair({ x: { band: { fill: theme.grid } }, y: false }), barY(rows, { x: 'month', y: 'revenue', color: 'channel', inset: 1, radius: { end: 4 }, stroke: theme.background, strokeWidth: 2, states: [{ when: { focus: 'unmatched' }, style: { fillOpacity: 0.5 } }] })],
            scales: { x: { scale: () => scaleBand<string>().padding(0.2) }, y: { scale: scaleLinear, nice: true, grid: true, axis: { line: false, ticks: { count: 4, format: (amount) => format.number(amount, { style: 'currency', currency: 'EUR', notation: 'compact' }) } } } },
            color: { scale: scaleOrdinal<string, string>().domain(['Desktop', 'Mobile', 'Partner']).range(theme.categorical) },
            focus: 'group-x',
        }),
    value: ({ datum: { revenue } }, { format }) => format.number(revenue, { style: 'currency', currency: 'EUR', maximumFractionDigits: 0 }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const StackedBarCases = Case.make(examplePage('StackedBar', Sales, StackedBarChart), {
    sales: { props: { data: sales, label: 'Revenue by channel', description: 'First half of the year, in euros' } },
    patterned: { props: { data: sales, label: 'Revenue by channel', theme: ChartTheme.make({ patterns: Array.map([45, 0, 135], (rotation) => Pattern.make({ cell: { width: 8, height: 8 }, mark: { _tag: 'Outline', data: 'M-4 0H4' }, stroke: { width: 2 }, rotation })) }) } },
    persian: { props: { data: rowsOf(['فروردین', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور']), label: 'درآمد هر کانال', locale: new Intl.Locale('fa') } },
    brushed: { props: { data: sales, label: 'Revenue by channel', brush: 'x' as const } },
    shared: { props: { data: sales, label: 'Revenue', twin: true } },
    elsewhere: { props: { data: sales, label: 'Revenue by channel', inspected: { value: 'Jul' } } },
    empty: { props: { data: [], label: 'Revenue by channel' } },
    pending: { props: { data: [], label: 'Revenue by channel', pending: true } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { StackedBarCases };
