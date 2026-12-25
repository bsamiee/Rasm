import { activityCalendar } from '@rasm/web-charts/activity-calendar';
import { chart } from '@rasm/web-charts/chart';
import { cell } from '@tanstack/charts/rect';
import { scaleBand } from '@tanstack/charts/scales/band';
import { defineChart } from '@tanstack/charts/scene';
import { scaleThreshold } from 'd3-scale';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Activity = Schema.Struct({ from: Schema.String, to: Schema.String, commits: Schema.Record(Schema.String, Schema.Int) });

// --- [FIXTURES] ------------------------------------------------------------------------

const HeatmapChart = chart({
    name: 'HeatmapChart',
    data: Activity,
    definition: ({ from, to, commits }, { format, locale, theme }) => {
        const { days, weeks, months, weekdays } = activityCalendar({ from: Temporal.PlainDate.from(from), to: Temporal.PlainDate.from(to) }, locale);
        const names = new Map(months.map(({ week, date }) => [week, format.date(date, { month: 'short' })]));
        return defineChart({
            marks: [
                cell(
                    days.map((day) => ({ ...day, count: commits[day.date.toString()] ?? 0 })),
                    { x: 'week', y: 'weekday', color: 'count', inset: 1.5, radius: 2 },
                ),
            ],
            scales: {
                x: { scale: scaleBand<number>().domain(weeks), axis: { line: false, ticks: { size: 0, values: [...names.keys()], format: (week) => names.get(week) ?? '' } } },
                y: {
                    scale: scaleBand<number>().domain(weekdays.keys()),
                    axis: {
                        line: false,
                        ticks: {
                            size: 0,
                            format: (row) =>
                                weekdays
                                    .slice(row, row + 1)
                                    .map((date) => format.date(date, { weekday: 'short' }))
                                    .join(''),
                        },
                    },
                },
            },
            color: {
                scale: scaleThreshold<number, string>()
                    .domain([1, 4, 7, 10])
                    .range([theme.grid, ...theme.sequential]),
            },
        });
    },
    title: ({ datum: { date } }, { format }) => format.date(date, { dateStyle: 'full' }),
    value: ({ datum: { count } }, { format }) => (count === 0 ? 'No activity' : format.count(count, { one: 'commit', other: 'commits' })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const quiet = { from: '2026-01-01', to: '2026-03-31', commits: { '2026-01-01': 3, '2026-01-09': 4, '2026-01-10': 12, '2026-02-02': 1, '2026-03-20': 8, '2026-03-31': 6 } };

const HeatmapCases = Case.make(examplePage('Heatmap', Activity, HeatmapChart), {
    activity: { props: { data: quiet, label: 'Commits by day' } },
    german: { props: { data: quiet, label: 'Commits je Tag', locale: new Intl.Locale('de') } },
    persian: { props: { data: quiet, label: 'تغییرات هر روز', locale: new Intl.Locale('fa') } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeatmapCases };
