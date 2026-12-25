import { chart } from '@rasm/web-charts/chart';
import { withLimits } from '@rasm/web-charts/with-limits';
import { barX, barY } from '@tanstack/charts/bar';
import { crosshair } from '@tanstack/charts/crosshair';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { defineChart } from '@tanstack/charts/scene';
import type { ChartDefinition, ChartValue } from '@tanstack/charts/types';
import { Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { channels } from '#/fixtures/channels.browser';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Amounts = Schema.Struct({ rows: Schema.Array(Schema.Struct({ name: Schema.String, amount: Schema.Finite })), names: Schema.Literals(['bottom', 'top', 'left']), title: Schema.optionalKey(Schema.String) });

// --- [FIXTURES] ------------------------------------------------------------------------

const amounts = (names: readonly string[]) => names.map((name, index) => ({ name, amount: 1 + ((index * 5) % 9) }));

const BarChart = chart({
    name: 'BarChart',
    data: Amounts,
    definition: ({ rows, names, title }): ChartDefinition<(typeof Amounts.Type)['rows'][number], ChartValue, ChartValue> => {
        const named = { scale: () => scaleBand<string>().padding(0.2), axis: { line: false } };
        const counted = { scale: withLimits(scaleLinear, undefined, { step: 1 }), nice: true, grid: true, ...(title !== undefined && { axis: { label: title } }) };
        return names === 'left'
            ? defineChart({ marks: [barX(rows, { x: 'amount', y: 'name' }), crosshair({ x: false, y: { label: true } })], scales: { x: counted, y: named }, focus: 'nearest-y' })
            : defineChart({ marks: [barY(rows, { x: 'name', y: 'amount' }), crosshair({ x: { label: true }, y: false })], scales: { x: { ...named, side: names }, y: counted }, focus: 'nearest-x' });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const BarCases = Case.make(examplePage('Bar', Amounts, BarChart), {
    english: { props: { data: { rows: amounts(channels.english), names: 'bottom' as const, title: 'Orders' }, label: 'Orders by channel' } },
    german: { props: { data: { rows: amounts(channels.german), names: 'bottom' as const, title: 'Bestellungen' }, label: 'Bestellungen nach Kanal', locale: new Intl.Locale('de') } },
    persian: { props: { data: { rows: amounts(channels.persian), names: 'bottom' as const, title: 'سفارش‌ها' }, label: 'سفارش‌ها به تفکیک کانال', locale: new Intl.Locale('fa') } },
    top: { props: { data: { rows: amounts(channels.english), names: 'top' as const }, label: 'Orders by channel' } },
    sideways: { props: { data: { rows: amounts(channels.english), names: 'left' as const }, label: 'Orders by channel' } },
    alike: { props: { data: { rows: amounts(channels.alike), names: 'bottom' as const }, label: 'Bestellungen nach Abteilung', locale: new Intl.Locale('de') } },
    longNames: {
        props: { data: { rows: amounts(['Landeshauptstadt Mecklenburg-Vorpommern', 'Verwaltungsgemeinschaft Oberes Zschopautal', 'Freie und Hansestadt Hamburg, Bezirk Altona']), names: 'left' as const, title: 'Orders received per working day, averaged over the last financial year and by region' }, label: 'Orders' },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BarCases };
