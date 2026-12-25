import { Chart } from '@rasm/web-charts/chart';
import { cell } from '@tanstack/charts/rect';
import { scaleBand } from '@tanstack/charts/scales/band';
import { defineChart } from '@tanstack/charts/scene';
import { scaleQuantize } from 'd3-scale';
import { Array, DateTime, Number, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page';

// --- [TYPES] ---------------------------------------------------------------------------

const Days = Schema.Array(Schema.Struct({ date: Schema.Date, commits: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const days = Array.makeBy(26 * 7, (index) => ({ date: DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 1, day: 1 + index })), commits: (index * 7) % 13 }));

const HeatmapChart = Chart.of({
    name: 'HeatmapChart',
    data: Days,
    definition: (rows, { format, locale, theme }) => {
        const { firstDay } = locale.maximize().getWeekInfo();
        const dateOf = ({ date }: (typeof Days.Type)[number]) => Temporal.Instant.fromEpochMilliseconds(date.getTime()).toZonedDateTimeISO('UTC').toPlainDate();
        const weekday = (day: (typeof Days.Type)[number]) => (dateOf(day).dayOfWeek - firstDay + 7) % 7;
        const week = (day: (typeof Days.Type)[number]) =>
            dateOf(day)
                .subtract({ days: weekday(day) })
                .toString();
        const months = rows.filter((day) => dateOf(day).day <= 7 && weekday(day) === 0).map(week);
        return defineChart({
            marks: [cell(rows, { x: week, y: weekday, color: 'commits', inset: 1.5, radius: 2 })],
            scales: {
                x: { scale: () => scaleBand<string>(), axis: { line: false, ticks: { size: 0, values: months, format: (start) => format.date(Temporal.PlainDate.from(start), { month: 'short', calendar: 'iso8601' }) } } },
                y: { scale: scaleBand<number>().domain([0, 1, 2, 3, 4, 5, 6]), axis: { line: false, ticks: { size: 0, format: (index) => format.date(Temporal.PlainDate.from('2024-01-01').add({ days: index + firstDay - 1 }), { weekday: 'short' }) } } },
            },
            color: {
                scale: scaleQuantize<string>()
                    .domain([0, Number.max(1, Number.ReducerMax.combineAll(rows.map(({ commits }) => commits)))])
                    .range(theme.sequential),
            },
        });
    },
    title: ({ datum: { date } }, { format }) => format.date(Temporal.Instant.fromEpochMilliseconds(date.getTime()).toZonedDateTimeISO('UTC').toPlainDate(), { dateStyle: 'full' }),
    value: ({ datum: { commits } }, { format }) => format.count(commits, { one: 'commit', other: 'commits' }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HeatmapCases = Case.make(examplePage('Heatmap', Days, HeatmapChart), { activity: { props: { data: days, label: 'Commits by day' } }, german: { props: { data: days, label: 'Commits je Tag', locale: new Intl.Locale('de') } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeatmapCases };
