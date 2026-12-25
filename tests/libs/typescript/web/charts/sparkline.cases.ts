import '@rasm/web-charts/charts.css';
import '@rasm/web-ui/styles/index.css';
import { cartesian } from '@rasm/web-charts/cartesian';
import { ChartContext } from '@rasm/web-charts/context';
import { sparkline } from '@rasm/web-charts/sparkline';
import { lineY } from '@tanstack/charts/line';
import { Function, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const define = Function.memoize((values: readonly number[]) => cartesian([lineY(values, { strokeWidth: 1.5 })], { scales: { y: { nice: false } } }));

const Trend = Html.component({ name: 'Trend', props: Schema.Struct({ label: Schema.String, values: Schema.Array(Schema.Finite) }), model: Schema.Null, message: Schema.Never, reads: { environment: { provider: ChartContext } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => sparkline(h, { definition: define(h.props.values), environment: h.reads.environment, label: h.props.label, id: h.id('trend') }),
});

const Table = Html.component({ name: 'Sparkline', props: Schema.Struct({ rows: Schema.Record(Schema.String, Schema.Array(Schema.Finite)) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.main(ChartContext(h, { props: { locale: new Intl.Locale('en-GB') }, view: () => h.ul.children(...Object.entries(h.props.rows).map(([label, values]) => h.li.key(label).children(`${label} `, Trend(h, { key: label, props: { label: `Trend of ${label}`, values } })))) })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SparklineCases = Case.make(Table, { trends: { props: { rows: { Orders: [3, 5, 4, 8, 7, 11], Returns: [4, 3, 3, 1, 2, 0] } } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SparklineCases };
