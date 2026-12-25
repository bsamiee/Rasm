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
        Supplied: { data, reported: Schema.optionalKey(Schema.String) },
        Read: { value: Schema.optionalKey(ChartInspection.Target.fields.value), reported: Schema.String },
        Selected: { interval: ChartInspection.Interval, reported: Schema.String },
        Switched: { series: Schema.String },
        Told: { reported: Schema.String },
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
            isPaired: Schema.optionalKey(Schema.Boolean),
            inspected: Schema.optionalKey(ChartInspection.Target),
            switches: Schema.optionalKey(Schema.Boolean),
            step: Schema.optionalKey(Schema.Finite),
        }),
        model: Schema.Struct({ supplied: Schema.NullOr(data), inspected: Schema.NullOr(ChartInspection.Target), selection: ChartInspection.Interval, hidden: Schema.Array(Schema.String), reported: Schema.String }),
        message: Message,
    }).make({
        init: () => ({ supplied: null, inspected: null, selection: {}, hidden: [], reported: '' }),
        update: ($, message) =>
            Message.match(message, {
                Supplied: ({ data: supplied, reported = $.model.reported }) => $.set({ ...$.model, supplied, reported }),
                Read: ({ value, reported }) => $.set({ ...$.model, inspected: value === undefined ? null : { value }, reported }),
                Selected: ({ interval, reported }) => $.set({ ...$.model, selection: interval, reported }),
                Switched: ({ series }) => $.set({ ...$.model, hidden: $.model.hidden.includes(series) ? $.model.hidden.filter((shown) => shown !== series) : [...$.model.hidden, series] }),
                Told: ({ reported }) => $.set({ ...$.model, reported }),
            }),
        view: (h, { supplied, inspected, selection, hidden, reported }) => {
            const { data: rows, label, description, locale = british, zone = 'utc', theme, markBudget, transition, brush, zoom, window, paused, pending, isPaired = false, inspected: shared, switches = false, step } = h.props;
            const draw = (key: string) =>
                Drawn(h, {
                    key,
                    props: {
                        data: supplied ?? rows,
                        ...(zoom !== undefined && { zoom: { axes: zoom, ...(step !== undefined && { step }) } }),
                        ...(window !== undefined && { window }),
                        label: isPaired ? `${label} ${key}` : label,
                        ...(description !== undefined && { description }),
                        ...(brush !== undefined && { brush, selection }),
                        ...(paused !== undefined && { paused }),
                        ...(pending !== undefined && { pending }),
                        ...(isPaired && { inspected }),
                        ...(shared !== undefined && { inspected: shared }),
                        ...(switches && { hidden }),
                    },
                    onEmit: (event) =>
                        Match.value(event).pipe(
                            Match.tagsExhaustive({
                                Inspected: ({ value, points }) => Message.Read({ ...(value !== null && { value }), reported: `Inspected ${points.map(({ yValue }) => String(yValue)).join(', ')}` }),
                                Picked: ({ points }) => Message.Told({ reported: `Picked ${points.map(({ yValue }) => String(yValue)).join(', ')}` }),
                                Paused: ({ paused: stopped }) => Message.Told({ reported: stopped ? 'Paused' : 'Resumed' }),
                                Toggled: ({ series }) => (switches ? Message.Switched({ series }) : Message.Told({ reported: `Toggled ${series}` })),
                                Brushed: ({ interval }) => Message.Selected({ interval, reported: `Brushed ${(interval.x ?? []).map(String).join(' to ')}` }),
                                Zoomed: ({ interval, settled }) => Message.Told({ reported: `${settled ? 'Zoomed' : 'Zooms'} ${(interval.x ?? []).map(String).join(' to ')}`.trim() }),
                            }),
                        ),
                    view: (parts) => parts.figure(h),
                });
            return h.main(
                LocaleProvider(h, {
                    props: { locale },
                    view: () => ChartProvider(h, { props: { format: formatOf(locale)[zone], ...(theme !== undefined && { theme }), ...(markBudget !== undefined && { markBudget }), ...(transition !== undefined && { transition }) }, view: () => h.div(draw('one'), isPaired && draw('two')) }),
                }),
                h.output(reported),
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { examplePage };
