import { chart } from '@rasm/web-charts/chart';
import { nestedSunburst } from '@rasm/web-charts/nested-sunburst';
import { defineChart } from '@tanstack/charts/scene';
import { Record, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Teams = Schema.Struct({ rows: Schema.Array(Schema.Struct({ path: Schema.String, people: Schema.Finite })), root: Schema.optionalKey(Schema.String) });

// --- [FIXTURES] ------------------------------------------------------------------------

const SunburstChart = chart({
    name: 'SunburstChart',
    data: Teams,
    definition: ({ rows, root }, { theme }) => defineChart({ marks: [nestedSunburst(rows, { path: ({ path }) => path, value: 'people', root, rings: { innerRadius: ({ radius }) => radius * 0.25, ringPadding: 2, stroke: theme.background, strokeWidth: 1 } })], scales: { x: null, y: null }, focusRing: false }),
});

const teams = (people: Record.ReadonlyRecord<string, number>) => Record.collect(people, (path, count) => ({ path, people: count }));

const company = teams({ 'Engineering/Backend/API': 14, 'Engineering/Backend/Storage': 9, 'Engineering/Frontend/Web': 11, 'Engineering/Frontend/Mobile': 7, 'Engineering/Platform': 6, 'Design/Product': 8, 'Design/Brand': 3, 'Sales/Europe': 12, 'Sales/Americas': 10, 'Sales/Asia': 4, Finance: 5 });

// --- [COMPOSITION] ---------------------------------------------------------------------

const SunburstCases = Case.make(examplePage('Sunburst', Teams, SunburstChart), {
    teams: { props: { data: { rows: company }, label: 'People by team' } },
    corrected: { props: { data: { rows: teams({ 'Design/Moved': -3, 'Design/Product': 8, Finance: 5 }) }, label: 'People by team' } },
    opened: { props: { data: { rows: company, root: '/Engineering' }, label: 'People by team' } },
    persian: { props: { data: { rows: teams({ 'مهندسی/زیرساخت': 14, 'مهندسی/وب': 11, 'مهندسی/موبایل': 7, 'طراحی/محصول': 8, 'طراحی/برند': 3, 'فروش/تهران': 12, 'فروش/شیراز': 6 }) }, label: 'نفرات هر تیم', locale: new Intl.Locale('fa') } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SunburstCases };
