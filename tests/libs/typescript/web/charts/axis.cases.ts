import { chart } from '@rasm/web-charts/chart';
import { reference } from '@rasm/web-charts/reference';
import { withLimits } from '@rasm/web-charts/with-limits';
import { bandX } from '@tanstack/charts/band';
import { barY } from '@tanstack/charts/bar';
import { crosshair } from '@tanstack/charts/crosshair';
import { lineY } from '@tanstack/charts/line';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defineChart } from '@tanstack/charts/scene';
import type { ChartDefinition, ChartValue } from '@tanstack/charts/types';
import { DateTime, Record, Schema, Struct } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [VALUES] --------------------------------------------------------------------------

const numbered = { scale: scaleLinear, nice: true, grid: true } as const;

// --- [FIXTURES] ------------------------------------------------------------------------

const day = (count: number) => DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 3, day: 1 + count }));
const daily = (levels: readonly (number | null)[]) => levels.map((level, index) => ({ at: day(index), level }));

const definitions = {
    millions: defineChart({ marks: [lineY(daily([12_000_000, 48_000_000, 31_000_000]), { x: 'at', y: 'level' })], scales: { x: { scale: scaleUtc }, y: numbered } }),
    statedPast: defineChart({ marks: [lineY(daily([1, 40, 12]), { x: 'at', y: 'level' })], scales: { x: { scale: scaleUtc }, y: { ...numbered, axis: { ticks: { values: [0, 50, 100] } } } } }),
    statedOutside: defineChart({ marks: [lineY(daily([1, 40, 12]), { x: 'at', y: 'level' })], scales: { x: { scale: scaleUtc }, y: { scale: scaleLinear().domain([0, 60]), axis: { ticks: { values: [0, 50, 100] } } } } }),
    nothing: defineChart({ marks: [lineY(daily([null, null, null]), { x: 'at', y: 'level' })], scales: { x: { scale: scaleUtc }, y: numbered } }),
    nothingLimited: defineChart({ marks: [lineY(daily([null, null, null]), { x: 'at', y: 'level' })], scales: { x: { scale: scaleUtc }, y: { ...numbered, scale: withLimits(scaleLinear, () => [0, 100]) } } }),
    gaps: defineChart({
        marks: [
            bandX(['Feb'], { x: (month) => month, fillOpacity: 0.2 }),
            barY(
                [
                    { month: 'Jan', series: 'Shop', level: 3 },
                    { month: 'Mar', series: 'Shop', level: 5 },
                    { month: 'Jan', series: 'Phone', level: 2 },
                    { month: 'Feb', series: 'Phone', level: 4 },
                    { month: 'Mar', series: 'Phone', level: 3 },
                ],
                { x: 'month', y: 'level', color: 'series' },
            ),
        ],
        scales: { x: { scale: () => scaleBand<string>().padding(0.2) }, y: numbered },
    }),
    dailyBars: defineChart({ marks: [barY(daily([4, 7, 3, 6, 5]), { x: 'at', y: 'level' })], scales: { x: { scale: scaleUtc }, y: numbered } }),
    targets: defineChart({
        marks: [
            reference({ y: [12, 24], label: 'Usual range' }),
            reference({ x: [day(2), null], label: 'Forecast' }),
            lineY(daily([14, 21, 18, 25]), { x: 'at', y: 'level' }),
            reference({ y: 20, label: 'Target' }),
            reference({ y: 4000, label: 'Capacity 4,000' }),
            reference({ x: day(1), label: 'Launch' }),
            crosshair({ x: { label: true }, y: false }),
        ],
        scales: { x: { scale: scaleUtc }, y: numbered },
        focus: 'nearest-x',
    }),
} as const satisfies Record.ReadonlyRecord<string, ChartDefinition<unknown, ChartValue, ChartValue>>;

const Kind = Schema.Struct({ kind: Schema.Literals(Struct.keys(definitions)) });

const AxisChart = chart({ name: 'AxisChart', data: Kind, definition: ({ kind }): ChartDefinition<unknown, ChartValue, ChartValue> => definitions[kind] });

// --- [COMPOSITION] ---------------------------------------------------------------------

const AxisCases = Case.make(
    examplePage('Axis', Kind, AxisChart),
    Record.map(definitions, (_definition, kind) => ({ props: { data: { kind }, label: kind } })),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AxisCases };
