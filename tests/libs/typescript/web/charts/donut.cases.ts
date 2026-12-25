import { chart } from '@rasm/web-charts/chart';
import { fitPolar } from '@rasm/web-charts/fit-polar';
import { pieSlices } from '@rasm/web-charts/pie-slices';
import { polar, radialArc } from '@tanstack/charts/polar';
import { defineChart } from '@tanstack/charts/scene';
import { Array, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Shares = Schema.Struct({ rows: Schema.Array(Schema.Struct({ browser: Schema.String, visits: Schema.Finite })), hole: Schema.optionalKey(Schema.Finite), sweep: Schema.optionalKey(Schema.Tuple([Schema.Finite, Schema.Finite])) });

// --- [FIXTURES] ------------------------------------------------------------------------

const DonutChart = chart({
    name: 'DonutChart',
    data: Shares,
    definition: ({ rows, hole = 0.6, sweep: [startAngle, endAngle] = [0, 2 * Math.PI] }, { format, theme }) =>
        defineChart({
            marks: [
                fitPolar(
                    polar({
                        marks: [radialArc(pieSlices(rows, { value: 'visits', startAngle, endAngle }), { innerRadius: ({ radius }) => radius * hole, padAngle: () => 0.02, padRadius: 100, cornerRadius: 4, color: 'browser', key: 'browser' })],
                        states: [{ when: { focus: 'unmatched' }, style: { opacity: theme.dimmedOpacity } }],
                        scales: { angle: null, radius: null },
                        startAngle,
                        endAngle,
                    }),
                    { name: ({ browser }) => browser, value: ({ visits }) => visits, detail: ({ fraction }) => format.number(fraction, { style: 'percent', maximumFractionDigits: 1 }) },
                ),
            ],
            scales: { x: null, y: null },
            focusRing: false,
        }),
});

const shares = (names: readonly string[], visits: readonly number[]) => Array.zipWith(names, visits, (browser, count) => ({ browser, visits: count }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const DonutCases = Case.make(examplePage('Donut', Shares, DonutChart), {
    visits: { props: { data: { rows: shares(['Chrome', 'Safari', 'Firefox'], [6400, 1900, 700]) }, label: 'Visits by browser' } },
    crowded: { props: { data: { rows: shares(['Chrome', 'Safari', 'Edge', 'Firefox', 'Samsung Internet', 'Opera', 'UC Browser', 'Android Browser', 'Brave', 'Vivaldi', 'Internet Explorer'], [400, 250, 120, 60, 50, 40, 30, 20, 15, 10, 5]), hole: 0 }, label: 'Visits by browser' } },
    refunded: { props: { data: { rows: shares(['Sales', 'Refunds', 'Fees'], [800, -300, 200]) }, label: 'Income by kind' } },
    onlyRefunds: { props: { data: { rows: shares(['Refunds', 'Losses'], [-300, -20]) }, label: 'Income by kind' } },
    half: { props: { data: { rows: shares(['Chrome', 'Safari', 'Firefox'], [6400, 1900, 700]), sweep: [-Math.PI / 2, Math.PI / 2] as const }, label: 'Visits by browser' } },
    persian: { props: { data: { rows: shares(['کروم', 'سافاری', 'اج', 'فایرفاکس', 'سامسونگ اینترنت', 'اپرا'], [6400, 1900, 700, 300, 200, 90]) }, label: 'بازدید بر پایهٔ مرورگر', locale: new Intl.Locale('fa') } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { DonutCases };
