import type { Format } from '@rasm/intl/format';
import type { ChartAxisLabelOptions, ChartAxisPresentationOptions, ChartAxisSide, ChartAxisTickLabelThinOptions, ChartAxisTickOptions, ChartGuideLineStyle, ChartPositionScaleOptions, ChartValue } from '@tanstack/charts/types';
import { pairs, range, tickStep } from 'd3-array';
import { Array, DateTime, Function, Iterable, Match, Number, Option, Order, Predicate, pipe } from 'effect';
import { fitText } from '#/scene/fit-text';
import { mapScale, type Scale } from '#/scene/map-scale';
import { remember } from '#/scene/remember';

// --- [VALUES] --------------------------------------------------------------------------

const DROP = 0.8;

const FIRST = { year: 0, month: 1, day: 1, hour: 0, minute: 0, second: 0, millisecond: 0 } as const;

const PLAIN = { dateStyle: undefined, timeStyle: undefined } as const;

const CLOCK = { ...PLAIN, hour: 'numeric', minute: 'numeric' } as const;

const DAY = { ...PLAIN, month: 'short', day: 'numeric' } as const;

const YEAR = { ...PLAIN, year: 'numeric' } as const;

const DECIMAL = Array.flatten(Array.map(Array.make(1, 10, 100), (scale) => Array.map(Array.make(1, 2, 5), (step) => scale * step)));

const CLOCK_STEPS = [1, 2, 5, 10, 15, 30] as const;

const UNITS = [
    { unit: 'millisecond', steps: DECIMAL, label: { ...PLAIN, minute: 'numeric', second: 'numeric', fractionalSecondDigits: 3 }, above: 'minute' },
    { unit: 'second', steps: CLOCK_STEPS, label: { ...CLOCK, second: 'numeric' }, above: 'day' },
    { unit: 'minute', steps: CLOCK_STEPS, label: CLOCK, above: 'day' },
    { unit: 'hour', steps: [1, 2, 3, 6, 12], label: CLOCK, above: 'day' },
    { unit: 'day', steps: [1, 2], label: DAY, above: 'day' },
    { unit: 'week', steps: [1], label: DAY, above: 'day' },
    { unit: 'month', steps: [1, 2, 3, 6], label: { ...PLAIN, month: 'short' }, above: 'year' },
    { unit: 'year', steps: Array.append(DECIMAL, 1000), label: YEAR, above: 'year' },
] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Labels = Exclude<ChartAxisPresentationOptions['tickLabels'], false | undefined>;

interface Limited {
    readonly limits?: (extent: readonly [ChartValue, ChartValue]) => readonly [ChartValue, ChartValue];
    readonly step?: number;
}

interface Axis {
    readonly side: ChartAxisSide;
    readonly format: Format;
    readonly zone: { readonly timeZone: string; readonly calendar: string; readonly firstDay: number };
    readonly text: (value: ChartValue) => string;
    readonly stroke: string;
    readonly fontSize: number;
    readonly leading: number;
    readonly labelLines: number;
    readonly measure: (line: string, style: { readonly fontSize: number; readonly fontWeight?: number }) => number;
    readonly crossLength: number;
    readonly overhang: number;
    readonly title: ChartAxisLabelOptions | undefined;
    readonly rightToLeft: boolean;
    readonly empty: boolean;
    readonly order?: readonly ChartValue[];
    readonly room?: readonly [number, number];
    readonly turn?: number;
    readonly cuts?: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValue = Predicate.or(Predicate.isDate, Predicate.or(Predicate.isString, Predicate.isNumber));

const keyOf = (value: ChartValue) => (Predicate.isDate(value) ? value.getTime() : value);

const dateOf = Function.flow((millis: number) => DateTime.makeUnsafe(millis), DateTime.toDateUtc);

// --- [TIME]

const floorTo = (date: Temporal.ZonedDateTime, unit: (typeof UNITS)[number]['unit'], step: number, firstDay: number) =>
    unit === 'week' ? date.startOfDay().subtract({ days: (date.dayOfWeek - firstDay + date.daysInWeek) % date.daysInWeek }) : date.with({ ...Object.fromEntries(Object.entries(FIRST).slice(Object.keys(FIRST).indexOf(unit))), [unit]: date[unit] - ((date[unit] - FIRST[unit]) % step) });

const calendar = ({ format, zone: { timeZone, calendar: system, firstDay } }: Axis, domain: readonly ChartValue[], count: number, shortest: number) => {
    const [first = 0, last = first] = domain.map(globalThis.Number).toSorted(Number.Order);
    const targetLength = Math.max(shortest, (last - first) / count);
    const toZoned = (millis: number) => Temporal.Instant.fromEpochMilliseconds(millis).toZonedDateTimeISO(timeZone).withCalendar(system);
    const start = toZoned(first);
    const intervals = Array.flatten(
        Array.map(UNITS, ({ unit, steps, label, above }) => {
            const length = Temporal.Duration.from({ [`${unit}s`]: 1 }).total({ unit: 'milliseconds', relativeTo: start });
            return Array.map(steps, (step) => ({ unit, step, label, above, distance: Math.abs(Math.log((length * step) / targetLength)) }));
        }),
    );
    const { unit, step, label, above } = Array.min(
        intervals,
        Order.mapInput(Number.Order, (interval: (typeof intervals)[number]) => interval.distance),
    );
    const next = (tick: Temporal.ZonedDateTime) => floorTo(unit === 'hour' ? tick.toPlainDateTime().add({ hours: step }).toZonedDateTime(timeZone) : tick.add({ [`${unit}s`]: step }), unit, step, firstDay);
    const ticks = Array.unfold(
        Option.some(floorTo(start, unit, step, firstDay)),
        Option.map((tick) => [tick.epochMilliseconds, tick.epochMilliseconds < last ? Option.some(next(tick)) : Option.none<Temporal.ZonedDateTime>()] as const),
    );
    const ends = [ticks[0] ?? first, ticks.at(-1) ?? last];
    return {
        ends: (keyOf(domain[0] ?? first) === first ? ends : ends.toReversed()).map(dateOf),
        values: ticks.filter(Number.between({ minimum: first, maximum: last })).map(dateOf),
        text: (value: ChartValue) => {
            const tick = toZoned(globalThis.Number(value));
            return format.date(tick.toInstant(), tick.equals(floorTo(tick, above, 1, firstDay)) ? { minute: CLOCK, day: DAY, year: YEAR }[above] : label);
        },
    };
};

// --- [NUMBERS]

const digitsOf = (step: number) => Number.clamp(Math.ceil(-Math.log10(step)), { minimum: 0, maximum: 20 });

const amounts = (domain: readonly ChartValue[], native: Scale['ticks'], unit: number | undefined, count: number) => {
    const [first = 0, last = first] = domain.map(globalThis.Number).toSorted(Number.Order);
    const multiple = unit === undefined ? 0 : unit * Math.max(1, tickStep(0, (last - first) / unit, count));
    const index = (value: number) => Number.round(value / multiple, 9);
    return multiple === 0 ? (native?.(count) ?? []) : range(Math.ceil(index(first)), Math.floor(index(last)) + 1).map((tick) => Number.round(tick * multiple, digitsOf(multiple)));
};

const spell = (values: readonly ChartValue[], format: Format) => {
    const numbers = values.map(globalThis.Number);
    const steps = pairs(numbers, (one, other) => Math.abs(other - one)).filter((step) => step > 0);
    const step = steps.length === 0 ? 1 : Number.ReducerMin.combineAll(steps);
    const reach = Math.floor(Math.log10(Number.ReducerMax.combineAll(numbers.map(Math.abs)) || 1));
    const notation = Match.value(reach).pipe(
        Match.when(Number.between({ minimum: 4, maximum: 14 }), () => 'compact' as const),
        Match.when(Number.between({ minimum: -5, maximum: 3 }), () => 'standard' as const),
        Match.orElse(() => 'scientific' as const),
    );
    return (value: ChartValue) => {
        const amount = globalThis.Number(value);
        const digits = Math.floor(Math.log10(Math.abs(amount) || 1)) - Math.floor(Math.log10(step)) + 1;
        return format.number(amount, notation === 'standard' ? { maximumFractionDigits: digitsOf(step) } : { notation, maximumSignificantDigits: Number.clamp(digits, { minimum: 1, maximum: 21 }) });
    };
};

// --- [LABELS]

const arrange = ({ values, text }: { readonly values: readonly ChartValue[]; readonly text: (value: ChartValue) => string }, scale: Scale, { side, crossLength, overhang, leading, fontSize, labelLines, cuts = false, measure }: Axis, { thin = {}, rotate = 0, fontSize: size = fontSize, fontWeight }: Labels) => {
    const style = { fontSize: Predicate.isNumber(size) ? size : fontSize, ...(Predicate.isNumber(fontWeight) && { fontWeight }) };
    const { minGap = style.fontSize / 2, priority, keep = [] }: ChartAxisTickLabelThinOptions = Predicate.isBoolean(thin) ? {} : thin;
    const [start = 0, end = start] = scale.range().toSorted(Number.Order);
    const turn = (rotate * Math.PI) / 180;
    const level = side === 'top' || side === 'bottom';
    const rise = Math.abs(level ? Math.sin(turn) : Math.cos(turn));
    const run = Math.abs(level ? Math.cos(turn) : Math.sin(turn));
    const line = leading * style.fontSize;
    const measureRow = (row: string) => measure(row, style);
    const extent = (label: string) => Math.min((label.split('\n').length * line) / rise, (Number.ReducerMax.combineAll(label.split('\n').map(measureRow)) + minGap) / run);
    const hasNames = values.some(Predicate.isString);
    const entries = values.map((value) => ({ key: keyOf(value), position: (scale(value) ?? Number.Number.NaN) + (scale.bandwidth?.() ?? 0) / 2, text: text(value) })).filter((entry) => entry.text !== '');
    const step = Number.ReducerMin.combineAll([end - start, ...pairs(entries, (one, other) => Math.abs(other.position - one.position))]);
    const fixedKeys = new Set([...keep.map(keyOf), ...(priority === 'ends' ? [entries[0]?.key, entries.at(-1)?.key] : [])]);
    const clears = (one: { readonly position: number; readonly text: string }, other: { readonly position: number; readonly text: string }) => Math.abs(other.position - one.position) >= (extent(one.text) + extent(other.text)) / 2;
    const space = (position: number) => (hasNames && rise === 0 ? 2 * (overhang + Math.min(position - start, end - position)) : end - start);
    const attempt = (every: number, fit: (label: string, position: number) => { readonly text: string; readonly whole: boolean }) => {
        const fitted = entries
            .map((entry, index) => ({ ...entry, stays: fixedKeys.has(entry.key), due: index % every === 0 }))
            .filter(({ stays, due }) => stays || due)
            .map((entry) => ({ ...entry, ...fit(entry.text, entry.position) }));
        const stays = fitted.filter((entry) => entry.stays);
        const visibleEntries = fitted.filter((entry) => entry.stays || stays.every((other) => clears(entry, other)));
        return { every, labels: new Map(visibleEntries.map((entry) => [entry.key, entry.text])), clear: pairs(visibleEntries, clears).every(Boolean) && visibleEntries.every((entry) => extent(entry.text) <= Math.min(end - start, space(entry.position))) && (rise > 0 || visibleEntries.every(({ whole }) => whole)) };
    };
    const whole = (label: string) => ({ text: label, whole: true });
    const wrapped = (every: number) => (label: string, position: number) =>
        fitText(label, { width: Option.getOrElse(Number.divide(crossLength - run * line, rise), () => Math.min(every * step, space(position)) - minGap), lines: turn === 0 ? Number.clamp(Math.floor((level ? crossLength : every * step) / line), { minimum: 1, maximum: labelLines }) : 1, measure: measureRow });
    const fits = (every: number) => [...(hasNames && rise > 0 ? [] : [whole]), ...(hasNames ? [wrapped(every)] : [])].map((fit) => ({ every, fit }));
    const most = Math.max(1, entries.length);
    const narrowest = Number.ReducerMin.combineAll(entries.map((entry) => extent(entry.text))) / (hasNames && rise === 0 ? labelLines : 1);
    const attempts = Iterable.map(Iterable.flatMap(Iterable.range(Number.clamp(Math.ceil(narrowest / step), { minimum: 1, maximum: most }), most), fits), ({ every, fit }) => attempt(every, fit));
    const forced = [...(thin === false ? [whole] : []), ...(cuts ? [wrapped(1)] : [])].map((fit) => attempt(1, fit));
    return (
        forced[0] ??
        Option.getOrElse(
            Iterable.findFirst(attempts, ({ clear }) => clear),
            () => attempt(most, hasNames ? wrapped(most) : whole),
        )
    );
};

// --- [SCALE]

const widen = (values: readonly ChartValue[], { limits }: Limited): readonly ChartValue[] => {
    const numbers = values.map(globalThis.Number);
    const read = values.some(Predicate.isDate) ? dateOf : Function.identity<number>;
    const low = read(Number.ReducerMin.combineAll(numbers));
    const high = read(Number.ReducerMax.combineAll(numbers));
    return limits?.([low, high]) ?? [low, high];
};

const loosen = (ends: readonly ChartValue[], [before, after]: readonly [number, number] = [0, 0]): readonly ChartValue[] => {
    const read = ends.some(Predicate.isDate) ? dateOf : Function.identity<number>;
    return ends.map((end, index) => read(globalThis.Number(end) + (index === 0 ? -before : after)));
};

const isLimited = (source: unknown): source is Limited => Predicate.hasProperty(source, 'limits');

const present = (source: ChartPositionScaleOptions['scale'], axis: Axis, { values: tickValues, format }: Pick<ChartAxisTickOptions<ChartValue>, 'values' | 'format'>, labels: Labels | false, isNiced: boolean): ChartPositionScaleOptions['scale'] => {
    const limited: Limited = isLimited(source) ? source : {};
    const calendars = remember(({ domain, count }: { readonly domain: readonly ChartValue[]; readonly count: number }) => calendar(axis, domain, count, limited.step ?? 0));
    const lifts = axis.side === 'top' && (labels === false || (labels.rotate ?? 0) === 0);
    return mapScale(source, (scale, inferred) => {
        const { bandwidth, copy, domain, nice, ticks } = scale;
        const kind = Match.value({ discrete: bandwidth !== undefined || ticks === undefined, dated: domain().some(Predicate.isDate) }).pipe(
            Match.when({ discrete: true }, () => 'discrete' as const),
            Match.when({ dated: true }, () => 'dated' as const),
            Match.orElse(() => 'numeric' as const),
        );
        const dates = (count: number) => calendars({ domain: domain(), count });
        const selected = () => {
            const [minimum = 0, maximum = minimum] = domain().map(globalThis.Number).toSorted(Number.Order);
            const inDomain = Number.between({ minimum, maximum });
            return tickValues?.filter((value) => inDomain(globalThis.Number(value)));
        };
        const read = {
            discrete: () => ({ values: tickValues?.filter((value) => scale(value) !== undefined) ?? domain(), text: axis.text }),
            dated: (count: number) => ({ ...dates(count), ...(tickValues !== undefined && { values: selected() ?? [] }) }),
            numeric: (count: number) => {
                const values = selected() ?? amounts(domain(), ticks, limited.step, count);
                const native = copy().tickFormat?.(count);
                const text = spell(values, axis.format);
                return { values, text: (value: ChartValue) => (native?.(value) === '' ? '' : text(value)) };
            },
        }[kind];
        const seeds = { discrete: () => [], dated: () => (tickValues === undefined ? [] : widen(tickValues, limited)), numeric: () => (tickValues === undefined ? (limited.limits?.([Number.Number.NaN, Number.Number.NaN]) ?? []) : widen(tickValues, limited)) }[kind];
        const silent =
            inferred &&
            axis.empty &&
            Array.match(
                seeds().filter((value) => Number.Number.isFinite(globalThis.Number(value))),
                {
                    onEmpty: () => true,
                    onNonEmpty: (initial) => {
                        domain(initial);
                        return false;
                    },
                },
            );
        const lay = (count: number) => {
            const set = read(count);
            const text = silent ? Function.constant('') : (format ?? set.text);
            return { values: set.values, ...(labels === false ? { every: 1, labels: new Map(set.values.map((value) => [keyOf(value), text(value)])) } : arrange({ values: set.values, text }, scale, axis, labels)) };
        };
        const layouts = remember(({ count }: { readonly domain: readonly ChartValue[]; readonly range: readonly number[]; readonly count: number }) =>
            pipe(
                Iterable.makeBy((index) => count - index, { length: kind === 'discrete' ? 0 : count - 1 }),
                Iterable.map(lay),
                Iterable.findFirst(({ every }) => every === 1),
                Option.getOrElse(() => lay(1)),
            ),
        );
        const layout = (count: number) => layouts({ domain: domain(), range: scale.range(), count });
        const settle = (domainValues?: Iterable<ChartValue>) => {
            const whole = kind === 'discrete' ? (axis.order ?? domainValues ?? []) : widen([...(domainValues ?? []), ...(tickValues ?? [])], limited);
            return domainValues === undefined ? domain() : Object.assign(scale, { domain }).domain(kind === 'discrete' || isNiced ? whole : loosen([...whole], axis.room));
        };
        return Object.assign(scale, {
            ...(inferred && !axis.empty && { domain: settle }),
            ...((ticks !== undefined || bandwidth !== undefined) && { ticks: (count: number) => layout(count).values }),
            tickFormat: (count: number) => {
                const labelsByKey = layout(count).labels;
                return (value: ChartValue) => {
                    const lines = (labelsByKey.get(keyOf(value)) ?? '').split('\n');
                    return `${lifts && lines.join('') !== '' ? '\n'.repeat(Math.max(0, axis.labelLines - lines.length)) : ''}${lines.join('\n')}`;
                };
            },
            ...(kind !== 'discrete' && {
                nice: (count = 5) => {
                    const rounded = kind === 'dated' ? domain(dates(count).ends) : nice?.(count);
                    return axis.room === undefined ? rounded : domain(loosen(domain(), axis.room));
                },
            }),
        });
    });
};

// --- [PRESENTATION]

const resolveLine = (style: boolean | ChartGuideLineStyle | undefined, stroke: string) => (style === false ? false : { stroke, strokeOpacity: 1, ...(Predicate.isObject(style) && style) });

const presentScale = ({ scale, grid = false, axis: guide = {}, nice = false, ...options }: ChartPositionScaleOptions, axis: Axis): ChartPositionScaleOptions => {
    const { line, ticks = {}, tickLabels = {}, ...rest }: ChartAxisPresentationOptions = guide === false ? {} : guide;
    const { values, format, ...marks }: ChartAxisTickOptions = ticks === false ? {} : ticks;
    const onTop = axis.side === 'top';
    const labels = tickLabels === false ? false : { ...tickLabels, ...(axis.turn !== undefined && { rotate: axis.turn }) };
    const turned = labels !== false && (labels.rotate ?? 0) !== 0;
    return {
        ...options,
        scale: present(scale, axis, { ...(values !== undefined && { values: values.filter(isValue) }), ...(format !== undefined && { format }) }, labels, nice !== false),
        nice: nice === true ? 5 : nice,
        grid: resolveLine(grid, axis.stroke),
        axis: guide !== false && {
            ...rest,
            line: resolveLine(line, axis.stroke),
            ticks: ticks !== false && { ...marks, line: resolveLine(marks.line, axis.stroke) },
            tickLabels: labels !== false && {
                opacity: 1,
                fontSize: axis.fontSize,
                ...(onTop && { dy: (DROP + (turned ? 0 : (1 - axis.labelLines) * axis.leading)) * axis.fontSize }),
                ...(onTop && turned && { anchor: (labels.rotate ?? 0) < 0 === axis.rightToLeft ? ('end' as const) : ('start' as const) }),
                ...labels,
                thin: false,
            },
            ...(axis.title !== undefined && { label: axis.title }),
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { presentScale };
