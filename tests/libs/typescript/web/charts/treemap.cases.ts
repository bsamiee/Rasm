import { chart } from '@rasm/web-charts/chart';
import { Hierarchy } from '@rasm/web-charts/hierarchy';
import { nestedTreemap } from '@rasm/web-charts/nested-treemap';
import { defineChart } from '@tanstack/charts/scene';
import { Record, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Files = Schema.Struct({ rows: Schema.Array(Schema.Struct({ path: Schema.String, bytes: Schema.Finite })), root: Schema.optionalKey(Schema.String), levels: Schema.optionalKey(Schema.Int) });

// --- [FIXTURES] ------------------------------------------------------------------------

const TreemapChart = chart({
    name: 'TreemapChart',
    data: Files,
    definition: ({ rows, root, levels }, { format, theme }) =>
        defineChart({ marks: [nestedTreemap(Hierarchy.of(rows, { path: ({ path }) => path, value: 'bytes' }).open(root), { theme, detail: ({ amount }) => format.number(amount), ...(levels !== undefined && { levels }) })], scales: { x: null, y: null }, focusRing: false }),
});

const files = (sizes: Record.ReadonlyRecord<string, number>) => Record.collect(sizes, (path, bytes) => ({ path, bytes }));

const bundle = files({
    'app/routes/home.js': 42,
    'app/routes/settings.js': 31,
    'app/routes/reports.js': 58,
    'app/editor/toolbar.js': 24,
    'app/editor/canvas.js': 96,
    'app/editor/history.js': 12,
    'vendor/react-dom.js': 130,
    'vendor/scheduler.js': 5,
    'vendor/date-functions.js': 38,
    'vendor/chart/scales.js': 27,
    'vendor/chart/marks.js': 49,
    'vendor/chart/focus.js': 9,
    'styles/base.css': 18,
    'styles/components.css': 34,
    'styles/print.css': 3,
    'fonts/inter.woff2': 48,
    'fonts/vazirmatn.woff2': 71,
    'icons.svg': 22,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TreemapCases = Case.make(examplePage('Treemap', Files, TreemapChart), {
    bundle: { props: { data: { rows: bundle }, label: 'Kilobytes by file' } },
    changed: { props: { data: { rows: files({ 'app/added.js': 60, 'app/removed.js': -20, 'icons.svg': 40 }) }, label: 'Kilobytes added by file' } },
    level: { props: { data: { rows: bundle, levels: 1 }, label: 'Kilobytes by folder' } },
    opened: { props: { data: { rows: bundle, root: '/vendor' }, label: 'Kilobytes by file' } },
    persian: { props: { data: { rows: files({ 'فروش/تهران/حضوری': 420, 'فروش/تهران/اینترنتی': 310, 'فروش/اصفهان/حضوری': 150, 'فروش/شیراز/اینترنتی': 90, 'خدمات/نصب': 210, 'خدمات/تعمیر': 130, 'خدمات/مشاوره': 40, پژوهش: 120 }) }, label: 'درآمد', locale: new Intl.Locale('fa') } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TreemapCases };
