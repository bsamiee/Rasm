import '@rasm/web-charts/charts.css';
import '@rasm/web-ui/styles/ui.css';
import { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import type { chart } from '@rasm/web-charts/chart';
import { ChartInspection } from '@rasm/web-charts/inspection';
import { ChartProvider } from '@rasm/web-charts/provider';
import { ChartTheme } from '@rasm/web-charts/theme';
import { Transition } from '@rasm/web-motion/transition';
import { LocaleProvider } from '@rasm/web-ui/localization';
import type { ChartValue } from '@tanstack/charts/types';
import { Function, Match, Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const british = new Intl.Locale('en-GB');

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatOf = Function.memoize((locales: Intl.Locale) => Record.map({ utc: 'UTC', newYork: 'America/New_York', tehran: 'Asia/Tehran' }, (timeZone) => new Format({ locales, dateTimeFormat: { timeZone } })));

const examplePage = <Data extends object, D, X extends ChartValue, Y extends ChartValue>(name: string, data: Schema.Codec<Data, unknown>, Drawn: ReturnType<typeof chart<Data, D, X, Y>>) => {
    const Message = UiSchema.TaggedEnum({
        Supplied: { data, told: Schema.optionalKey(Schema.String) },
        Read: { value: Schema.optionalKey(ChartInspection.Target.fields.value), told: Schema.String },
        Selected: { interval: ChartInspection.Interval, told: Schema.String },
        Switched: { series: Schema.String },
        Told: { told: Schema.String },
    });
    return Html.component({
        name,
        props: Schema.Struct({
            data,
            label: Schema.String,
            description: Schema.optionalKey(Schema.String),
            locale: Schema.optionalKey(Locale),
            zone: Schema.optionalKey(Schema.Literals(['utc', 'newYork', 'tehran'])),
            theme: Schema.optionalKey(ChartTheme),
            markBudget: Schema.optionalKey(Schema.Int),
            transition: Schema.optionalKey(Transition),
            brush: Schema.optionalKey(ChartInspection.Axes),
            zoom: Schema.optionalKey(ChartInspection.Axes),
            window: Schema.optionalKey(ChartInspection.Interval),
            paused: Schema.optionalKey(Schema.Boolean),
            pending: Schema.optionalKey(Schema.Boolean),
            twin: Schema.optionalKey(Schema.Boolean),
            inspected: Schema.optionalKey(ChartInspection.Target),
            switches: Schema.optionalKey(Schema.Boolean),
            step: Schema.optionalKey(Schema.Finite),
        }),
        model: Schema.Struct({ supplied: Schema.NullOr(data), inspected: Schema.NullOr(ChartInspection.Target), selection: ChartInspection.Interval, hidden: Schema.Array(Schema.String), told: Schema.String }),
        message: Message,
    }).make({
        init: () => ({ supplied: null, inspected: null, selection: {}, hidden: [], told: '' }),
        update: ($, message) =>
            Message.match(message, {
                Supplied: ({ data: supplied, told = $.model.told }) => $.set({ ...$.model, supplied, told }),
                Read: ({ value, told }) => $.set({ ...$.model, inspected: value === undefined ? null : { value }, told }),
                Selected: ({ interval, told }) => $.set({ ...$.model, selection: interval, told }),
                Switched: ({ series }) => $.set({ ...$.model, hidden: $.model.hidden.includes(series) ? $.model.hidden.filter((shown) => shown !== series) : [...$.model.hidden, series] }),
                Told: ({ told }) => $.set({ ...$.model, told }),
            }),
        view: (h, { supplied, inspected, selection, hidden, told }) => {
            const { data: rows, label, description, locale = british, zone = 'utc', theme, markBudget, transition, brush, zoom, window, paused, pending, twin = false, inspected: shared, switches = false, step } = h.props;
            const draw = (key: string) =>
                Drawn(h, {
                    key,
                    props: {
                        data: supplied ?? rows,
                        ...(zoom !== undefined && { zoom: { axes: zoom, ...(step !== undefined && { step }) } }),
                        ...(window !== undefined && { window }),
                        label: twin ? `${label} ${key}` : label,
                        ...(description !== undefined && { description }),
                        ...(brush !== undefined && { brush, selection }),
                        ...(paused !== undefined && { paused }),
                        ...(pending !== undefined && { pending }),
                        ...(twin && { inspected }),
                        ...(shared !== undefined && { inspected: shared }),
                        ...(switches && { hidden }),
                    },
                    onEmit: (event) =>
                        Match.value(event).pipe(
                            Match.tagsExhaustive({
                                Inspected: ({ value, points }) => Message.Read({ ...(value !== null && { value }), told: `Inspected ${points.map(({ yValue }) => String(yValue)).join(', ')}` }),
                                Picked: ({ points }) => Message.Told({ told: `Picked ${points.map(({ yValue }) => String(yValue)).join(', ')}` }),
                                Paused: ({ paused: stopped }) => Message.Told({ told: stopped ? 'Paused' : 'Resumed' }),
                                Toggled: ({ series }) => (switches ? Message.Switched({ series }) : Message.Told({ told: `Toggled ${series}` })),
                                Brushed: ({ interval }) => Message.Selected({ interval, told: `Brushed ${(interval.x ?? []).map(String).join(' to ')}` }),
                                Zoomed: ({ interval, settled }) => Message.Told({ told: `${settled ? 'Zoomed' : 'Zooms'} ${(interval.x ?? []).map(String).join(' to ')}`.trim() }),
                            }),
                        ),
                    view: (parts) => parts.figure(h),
                });
            return h.main(
                LocaleProvider(h, {
                    props: { locale },
                    view: () => ChartProvider(h, { props: { format: formatOf(locale)[zone], ...(theme !== undefined && { theme }), ...(markBudget !== undefined && { markBudget }), ...(transition !== undefined && { transition }) }, view: () => h.div(draw('one'), twin && draw('two')) }),
                }),
                h.output(told),
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { examplePage };
