import '@rasm/web-charts/charts.css';
import '@rasm/web-ui/styles/ui.css';
import { cartesian } from '@rasm/web-charts/cartesian';
import { ChartProvider } from '@rasm/web-charts/provider';
import { sparkline } from '@rasm/web-charts/sparkline';
import { lineY } from '@tanstack/charts/line';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Trend = sparkline({ name: 'Trend', data: Schema.Array(Schema.Finite), definition: (values) => cartesian([lineY(values, { strokeWidth: 1.5 })], { scales: { y: { nice: false } } }) });

const Table = Html.component({ name: 'Sparkline', props: Schema.Struct({ rows: Schema.Record(Schema.String, Schema.Array(Schema.Finite)) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.main(ChartProvider(h, { props: { locale: new Intl.Locale('en-GB') }, view: () => h.ul.children(...Object.entries(h.props.rows).map(([label, values]) => h.li.key(label).children(`${label} `, Trend(h, { key: label, props: { data: values, label: `Trend of ${label}` } })))) })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SparklineCases = Case.make(Table, { trends: { props: { rows: { Orders: [3, 5, 4, 8, 7, 11], Returns: [4, 3, 3, 1, 2, 0] } } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SparklineCases };
