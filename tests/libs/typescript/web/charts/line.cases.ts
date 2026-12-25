import { Chart } from '@rasm/web-charts/chart';
import { crosshair } from '@tanstack/charts/crosshair';
import { lineY } from '@tanstack/charts/line';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defineChart } from '@tanstack/charts/scene';
import { DateTime, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page';

// --- [TYPES] ---------------------------------------------------------------------------

const Levels = Schema.Struct({ rows: Schema.Array(Schema.Struct({ at: Schema.Date, level: Schema.NullOr(Schema.Finite) })), ticks: Schema.Int, reverse: Schema.optionalKey(Schema.Boolean) });

// --- [FIXTURES] ------------------------------------------------------------------------

const levels = (ticks: number, days: Readonly<Record<string, number | null>>) => ({ ticks, rows: Object.entries(days).map(([at, level]) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe(at)), level })) });

const LineChart = Chart.of({
    name: 'LineChart',
    data: Levels,
    recede: true,
    definition: ({ rows, ticks, reverse = false }) =>
        defineChart({ marks: [lineY(rows, { x: 'at', y: 'level' }), crosshair({ y: false, marker: true })], scales: { x: { scale: scaleUtc, reverse, axis: { ticks: { count: ticks } } }, y: { scale: scaleLinear, grid: true, axis: { ticks: { count: 5 } } } }, focus: 'nearest-x' }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const LineCases = Case.make(examplePage('Line', Levels, LineChart), {
    clockChange: { props: { data: levels(4, { '2026-03-08T05:00Z': 0, '2026-03-09T04:00Z': 4 }), label: 'Level', locale: new Intl.Locale('en-US'), zone: 'newYork' as const } },
    weeks: { props: { data: levels(4, { '2026-03-01': 0, '2026-03-31': 4 }), label: 'Level', locale: new Intl.Locale('en-US') } },
    german: { props: { data: levels(4, { '2026-03-01': 0, '2026-03-31': 0.5 }), label: 'Pegel', locale: new Intl.Locale('de') } },
    reversed: { props: { data: { ...levels(4, { '2026-03-01': 1, '2026-03-02': 3, '2026-03-03': 2, '2026-03-04': 4 }), reverse: true }, label: 'Level' } },
    fine: { props: { data: levels(4, { '2026-03-01': 1000, '2026-03-31': 1000.02 }), label: 'Level' } },
    elsewhere: { props: { data: levels(4, { '2026-03-01': 1, '2026-03-31': 4 }), label: 'Level', inspected: { value: DateTime.toDateUtc(DateTime.makeUnsafe('2026-12-01')) } } },
    persian: { props: { data: levels(6, { '2026-03-20T20:30Z': 0, '2026-09-22T20:30Z': 4 }), label: 'سطح', locale: new Intl.Locale('fa'), zone: 'tehran' as const } },
    gap: { props: { data: levels(4, { '2026-03-01': 1, '2026-03-02': 3, '2026-03-03': null, '2026-03-04': 2, '2026-03-05': null, '2026-03-06': 4, '2026-03-07': 5 }), label: 'Level' } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { LineCases };
