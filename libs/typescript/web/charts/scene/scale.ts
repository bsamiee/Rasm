import type { Format } from '@rasm/format/format';
import type { ChartAxisPresentationOptions, ChartGuideLineStyle, ChartPositionScaleOptions, ChartValue, ConfiguredScaleLike } from '@tanstack/charts/types';
import { Array, Match, Number, Option, Order, Predicate } from 'effect';
import { dateOf } from '#/date-of';
import { textOf } from '#/scene/text';

// --- [VALUES] --------------------------------------------------------------------------

const PLAIN = { dateStyle: undefined, timeStyle: undefined } as const;

const clock =
    (smallestUnit: 'minute' | 'second' | 'millisecond') =>
    (at: Temporal.ZonedDateTime, roundingIncrement = 1) =>
        at.round({ smallestUnit, roundingIncrement, roundingMode: 'floor' });

const YEAR = { label: { ...PLAIN, year: 'numeric' }, floor: (at: Temporal.ZonedDateTime, step = 1) => at.startOfDay().with({ day: 1, month: 1, year: at.year - (at.year % step) }) } as const;

const DAY = { label: { ...PLAIN, month: 'short', day: 'numeric' }, floor: (at: Temporal.ZonedDateTime, step = 1) => at.startOfDay().subtract({ days: (at.day - 1) % step }) } as const;

const MINUTE = { label: { ...PLAIN, hour: 'numeric', minute: 'numeric' }, floor: clock('minute') } as const;

const UNITS: Array.NonEmptyReadonlyArray<{
    readonly unit: keyof Temporal.DurationLikeObject;
    readonly length: number;
    readonly steps: Array.NonEmptyReadonlyArray<number>;
    readonly label: Intl.DateTimeFormatOptions;
    readonly floor: (at: Temporal.ZonedDateTime, step: number, firstDay: number) => Temporal.ZonedDateTime;
    readonly above: { readonly label: Intl.DateTimeFormatOptions; readonly floor: (at: Temporal.ZonedDateTime) => Temporal.ZonedDateTime };
}> = [
    { unit: 'milliseconds', length: 1, steps: [1, 2, 5, 10, 20, 50, 100, 200, 500], label: { ...PLAIN, minute: 'numeric', second: 'numeric', fractionalSecondDigits: 3 }, floor: clock('millisecond'), above: MINUTE },
    { unit: 'seconds', length: 1000, steps: [1, 2, 5, 10, 15, 30], label: { ...MINUTE.label, second: 'numeric' }, floor: clock('second'), above: DAY },
    { unit: 'minutes', length: 60_000, steps: [1, 2, 5, 10, 15, 30], ...MINUTE, above: DAY },
    { unit: 'hours', length: 3_600_000, steps: [1, 2, 3, 6, 12], label: MINUTE.label, floor: (at, step) => at.toPlainDate().toZonedDateTime({ timeZone: at.timeZoneId, plainTime: { hour: at.hour - (at.hour % step) } }), above: DAY },
    { unit: 'days', length: 86_400_000, steps: [1, 2], ...DAY, above: DAY },
    { unit: 'weeks', length: 604_800_000, steps: [1], label: DAY.label, floor: (at, _step, firstDay) => at.startOfDay().subtract({ days: (at.dayOfWeek - firstDay + 7) % 7 }), above: DAY },
    { unit: 'months', length: 2_629_746_000, steps: [1, 2, 3, 6], label: { ...PLAIN, month: 'short' }, floor: (at, step) => at.startOfDay().with({ day: 1, month: at.month - ((at.month - 1) % step) }), above: YEAR },
    { unit: 'years', length: 31_556_952_000, steps: [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000], ...YEAR, above: YEAR },
];

const INTERVALS = Array.flatMap(UNITS, ({ steps, length, ...unit }) => Array.map(steps, (step) => ({ ...unit, step, length: length * step })));

// --- [TYPES] ---------------------------------------------------------------------------

interface LocalScale extends Omit<ConfiguredScaleLike<ChartValue>, 'copy' | 'domain'> {
    (value: ChartValue): number | undefined;
    readonly copy: () => LocalScale;
    readonly domain: { (): readonly ChartValue[]; (values: Iterable<ChartValue>): unknown };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TIME]

const calendar = (format: Format, domain: Array.NonEmptyReadonlyArray<Date>, count: number) => {
    const { timeZone, calendar: system, locale } = new Intl.DateTimeFormat(format.locales, format.dateTimeFormat).resolvedOptions();
    const { firstDay } = new Intl.Locale(locale).getWeekInfo();
    const first = Array.min(domain, Order.Date);
    const last = Array.max(domain, Order.Date);
    const target = (last.getTime() - first.getTime()) / count;
    const { unit, step, label, floor, above } = Array.min(
        INTERVALS,
        Order.mapInput(Number.Order, ({ length }: (typeof INTERVALS)[number]) => Math.abs(Math.log(length / target))),
    );
    const at = (date: Date) => Temporal.Instant.fromEpochMilliseconds(date.getTime()).toZonedDateTimeISO(timeZone).withCalendar(system);
    const next = (tick: Temporal.ZonedDateTime) => floor(unit === 'hours' ? tick.toPlainDateTime().add({ hours: step }).toZonedDateTime(timeZone) : tick.add({ [unit]: step }), step, firstDay);
    const ticks = Array.unfold(
        Option.some(floor(at(first), step, firstDay)),
        Option.map((tick) => [dateOf(tick.epochMilliseconds), tick.epochMilliseconds < last.getTime() ? Option.some(next(tick)) : Option.none<Temporal.ZonedDateTime>()] as const),
    );
    const ends = [ticks[0] ?? first, ticks.at(-1) ?? last];
    return { ticks: ticks.filter((tick) => tick >= first && tick <= last), ends: first === domain[0] ? ends : ends.toReversed(), label: (date: Date) => format.date(at(date).toInstant(), at(date).equals(above.floor(at(date))) ? above.label : label) };
};

// --- [LOCALE]

const numeric = ({ ticks, tickFormat }: Pick<LocalScale, 'ticks' | 'tickFormat'>, format: Format) => ({
    tickFormat: (count: number) => {
        const [first = 0, second = first] = ticks?.(count).map(globalThis.Number) ?? [];
        const native = tickFormat?.(count);
        const maximumFractionDigits = Number.clamp(Math.ceil(-Math.log10(Math.abs(second - first) || 1)), { minimum: 0, maximum: 20 });
        return (value: ChartValue) => (native?.(value) === '' ? '' : format.number(globalThis.Number(value), { maximumFractionDigits }));
    },
});

const temporal = (domain: LocalScale['domain'], format: Format, text: (value: ChartValue) => string) => {
    const within = (count: number) => Array.match(domain().filter(Predicate.isDate), { onEmpty: Option.none, onNonEmpty: (dates) => Option.some(calendar(format, dates, count)) });
    return {
        ticks: (count: number) => Option.match(within(count), { onNone: () => [], onSome: ({ ticks }) => ticks }),
        tickFormat: (count: number) => {
            const interval = within(count);
            return (value: ChartValue) => (Predicate.isDate(value) ? Option.match(interval, { onNone: () => text(value), onSome: ({ label }) => label(value) }) : text(value));
        },
        nice: (count = 5) => Option.map(within(count), ({ ends }) => domain(ends)),
    };
};

const localize = (scale: LocalScale, format: Format): LocalScale => {
    const { copy, domain, ticks, tickFormat } = scale;
    const text = textOf(format);
    const spoken = Match.value({ continuous: ticks !== undefined, dated: domain().some(Predicate.isDate) }).pipe(
        Match.when({ continuous: false }, () => ({ tickFormat: () => text })),
        Match.when({ dated: true }, () => temporal(domain, format, text)),
        Match.orElse(() => numeric({ ...(ticks !== undefined && { ticks }), ...(tickFormat !== undefined && { tickFormat }) }, format)),
    );
    return Object.assign(scale, { copy: () => localize(copy(), format), ...spoken });
};

// --- [PRESENTATION]

const solid = (style: boolean | ChartGuideLineStyle | undefined, stroke: string) => (style === false ? false : { stroke, strokeOpacity: 1, ...(Predicate.isObject(style) && style) });

const presentAxis = ({ line, ticks = {}, tickLabels = {}, label, ...axis }: ChartAxisPresentationOptions, stroke: string): ChartAxisPresentationOptions => ({
    ...axis,
    line: solid(line, stroke),
    ticks: ticks === false ? false : { ...ticks, line: solid(ticks.line, stroke) },
    tickLabels: tickLabels === false ? false : { opacity: 1, ...tickLabels },
    ...(label !== undefined && { label: { opacity: 1, ...(Predicate.isString(label) ? { text: label } : label) } }),
});

const present = (scale: unknown, format: Format): ChartPositionScaleOptions['scale'] =>
    Match.value(scale).pipe(
        Match.when(
            (source: unknown): source is LocalScale => Predicate.isFunction(source) && 'copy' in source,
            (configured) => localize(configured.copy(), format),
        ),
        Match.when(
            (source: unknown): source is () => unknown => Predicate.isFunction(source),
            (factory) => () => present(factory(), format),
        ),
        Match.orElseAbsurd,
    );

const presentScale = ({ scale, grid = false, axis = {}, ...options }: ChartPositionScaleOptions, format: Format, stroke: string): ChartPositionScaleOptions => ({ ...options, scale: present(scale, format), grid: solid(grid, stroke), axis: axis === false ? false : presentAxis(axis, stroke) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { presentScale };
