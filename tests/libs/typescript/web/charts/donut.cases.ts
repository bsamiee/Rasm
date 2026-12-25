import { chart } from '@rasm/web-charts/chart';
import { pie, polar, radialArc } from '@tanstack/charts/polar';
import { defineChart } from '@tanstack/charts/scene';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Shares = Schema.Array(Schema.Struct({ browser: Schema.String, visits: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const DonutChart = chart({
    name: 'DonutChart',
    data: Shares,
    definition: (rows, { theme }) =>
        defineChart({
            marks: [polar({ inset: 8, marks: [radialArc(pie(rows, { value: 'visits' }), { innerRadius: ({ radius }) => radius * 0.6, cornerRadius: 4, color: 'browser', key: 'browser', stroke: theme.background, strokeWidth: 2 })], scales: { angle: null, radius: null } })],
            scales: { x: null, y: null },
            focusRing: false,
        }),
    title: ({ datum: { browser } }) => browser,
    value: ({ datum: { visits } }, { format }) => format.number(visits),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DonutCases = Case.make(examplePage('Donut', Shares, DonutChart), {
    visits: {
        props: {
            data: [
                { browser: 'Chrome', visits: 6400 },
                { browser: 'Safari', visits: 1900 },
                { browser: 'Firefox', visits: 700 },
            ],
            label: 'Visits by browser',
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { DonutCases };
