import { chart } from '@rasm/web-charts/chart';
import { flowDiagram } from '@rasm/web-charts/flow-diagram';
import { defineChart } from '@tanstack/charts/scene';
import { Array, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Flows = Schema.Array(Schema.Struct({ from: Schema.String, to: Schema.String, count: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const FlowChart = chart({ name: 'FlowChart', data: Flows, definition: (rows, { theme }) => defineChart({ marks: [flowDiagram(rows, { theme, source: ({ from }) => from, target: ({ to }) => to, value: ({ count }) => count })], scales: { x: null, y: null }, focusRing: false }) });

const flows = (...rows: readonly (readonly [from: string, to: string, count: number])[]) => rows.map(([from, to, count]) => ({ from, to, count }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const FlowCases = Case.make(examplePage('Flow', Flows, FlowChart), {
    orders: { props: { data: flows(['Search', 'Product', 420], ['Newsletter', 'Product', 180], ['Direct', 'Product', 90], ['Direct', 'Cart', 60], ['Product', 'Cart', 310], ['Product', 'Left', 380], ['Cart', 'Paid', 260], ['Cart', 'Left', 110]), label: 'Visits through the shop' } },
    returns: { props: { data: flows(['Opened', 'Triage', 300], ['Triage', 'Work', 240], ['Triage', 'Closed', 60], ['Work', 'Review', 280], ['Review', 'Closed', 230], ['Review', 'Work', 50], ['Closed', 'Triage', 20]), label: 'Tickets' } },
    crowded: { props: { data: Array.makeBy(24, (index) => ({ from: `Region ${1 + (index % 8)}`, to: `Warehouse number ${1 + ((index * 5) % 14)}`, count: 1 + ((index * 7) % 11) ** 2 })), label: 'Parcels' } },
    persian: { props: { data: flows(['جستجو', 'کالا', 420], ['خبرنامه', 'کالا', 180], ['کالا', 'سبد خرید', 310], ['کالا', 'ترک', 290], ['سبد خرید', 'پرداخت', 200], ['سبد خرید', 'ترک', 110], ['پرداخت', 'کالا', 40]), label: 'بازدیدهای فروشگاه', locale: new Intl.Locale('fa') } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FlowCases };
