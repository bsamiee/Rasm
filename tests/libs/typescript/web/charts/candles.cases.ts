import { Chart } from '@rasm/web-charts/chart';
import { barY } from '@tanstack/charts/bar';
import { crosshair } from '@tanstack/charts/crosshair';
import { link } from '@tanstack/charts/link';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defineChart } from '@tanstack/charts/scene';
import { Array, DateTime, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page';

// --- [TYPES] ---------------------------------------------------------------------------

const Candles = Schema.Array(Schema.Struct({ day: Schema.Date, open: Schema.Finite, close: Schema.Finite, low: Schema.Finite, high: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const candles = Array.makeBy(40, (index) => {
    const open = 100 + Math.sin(index / 4) * 8;
    const close = 100 + Math.sin((index + 1) / 4) * 8 + ((index * 7) % 5) - 2;
    return { day: DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 10, day: 1 + index })), open, close, low: Math.min(open, close) - 2, high: Math.max(open, close) + 2 };
});

const CandlesChart = Chart.of({
    name: 'CandlesChart',
    data: Candles,
    definition: (rows, { theme }) =>
        defineChart({
            marks: [link(rows, { x1: 'day', x2: 'day', y1: 'low', y2: 'high', stroke: theme.muted }), barY(rows, { x: 'day', y1: 'open', y2: 'close', color: ({ open, close }) => (close < open ? 'Fell' : 'Rose'), inset: 1 }), crosshair({ y: false })],
            scales: { x: { scale: scaleUtc }, y: { scale: scaleLinear, nice: true, grid: true } },
            color: { domain: ['Rose', 'Fell'] },
            focus: 'nearest-x',
        }),
    recede: true,
    value: ({ datum: { open, close, low, high } }, { format }) => `${format.range(open, close)} (${format.range(low, high)})`,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CandlesCases = Case.make(examplePage('Candles', Candles, CandlesChart), { autumn: { props: { data: candles, label: 'Price by day' } }, persian: { props: { data: candles, label: 'قیمت روزانه', locale: new Intl.Locale('fa') } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CandlesCases };
