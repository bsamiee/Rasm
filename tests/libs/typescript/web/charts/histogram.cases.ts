import { chart } from '@rasm/web-charts/chart';
import { rect } from '@tanstack/charts/rect';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { defineChart } from '@tanstack/charts/scene';
import { binX } from '@tanstack/charts/transform/bin';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Durations = Schema.Array(Schema.Finite);

// --- [FIXTURES] ------------------------------------------------------------------------

const HistogramChart = chart({
    name: 'HistogramChart',
    data: Durations,
    definition: (samples, { format }) => {
        const [first = 0] = samples;
        return defineChart({
            marks: [rect(binX(samples, { value: (duration) => duration, thresholds: 5, ...(samples.every((duration) => duration === first) && { domain: [first, first] }) }), { x1: 'x1', x2: 'x2', y1: () => 0, y2: 'value', inset: 0.5 })],
            scales: { x: { scale: scaleLinear, axis: { ticks: { format: (duration) => format.number(duration, { style: 'unit', unit: 'millisecond' }) } } }, y: { scale: scaleLinear, nice: true, grid: true } },
        });
    },
    value: ({ datum }, { format }) => format.number(datum.value),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HistogramCases = Case.make(examplePage('Histogram', Durations, HistogramChart), { durations: { props: { data: [12, 14, 18, 21, 22, 23, 27, 29, 34, 36, 48], label: 'Requests by duration' } }, equal: { props: { data: [10, 10, 10], label: 'Requests by duration' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { HistogramCases };
