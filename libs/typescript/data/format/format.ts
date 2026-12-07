import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Function, Option, type Record, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;
type ByteUnit = (typeof BYTE_UNITS)[number];
type PluralNoun = Partial<Record.ReadonlyRecord<Intl.LDMLPluralRule, string>> & { readonly other: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIGITS = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision' } as const satisfies Intl.NumberFormatOptions;
const BYTE_UNITS = ['byte', 'kilobyte', 'megabyte', 'gigabyte', 'terabyte', 'petabyte'] as const;
const RELATIVE_UNITS: Array.NonEmptyReadonlyArray<readonly [Intl.RelativeTimeFormatUnit, (span: Duration.Duration) => number, (count: number) => Duration.Duration]> = [
    ['year', (span) => Duration.toDays(span) / 365, (count) => Duration.days(count * 365)],
    ['month', (span) => Duration.toDays(span) / 30, (count) => Duration.days(count * 30)],
    ['week', Duration.toWeeks, Duration.weeks],
    ['day', Duration.toDays, Duration.days],
    ['hour', Duration.toHours, Duration.hours],
    ['minute', Duration.toMinutes, Duration.minutes],
    ['second', Duration.toSeconds, Duration.seconds],
];
const isNumericLiteral = Schema.is(Schema.TemplateLiteral([Schema.Finite]));

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly useGrouping?: Intl.NumberFormatOptionsUseGrouping;
    readonly listType?: Intl.ListFormatType;
    readonly durationStyle?: Intl.DurationFormatStyle;
    readonly byteDigits?: number;
    readonly dateStyle?: Intl.DateTimeFormatOptions['dateStyle'];
    readonly timeStyle?: Intl.DateTimeFormatOptions['timeStyle'];
    readonly timeZone?: string;
    readonly relativeNumeric?: Intl.RelativeTimeFormatNumeric;
}> {
    // --- [CACHES]

    static readonly #plural = Function.memoize((self: Format) => new Intl.PluralRules(self.locales, DIGITS));
    static readonly #count = Function.memoize((self: Format) => new Intl.NumberFormat(self.locales, { ...DIGITS, useGrouping: self.useGrouping, signDisplay: 'negative' }));
    static readonly #numeral = Function.memoize((self: Format) => new Intl.NumberFormat(self.locales, { useGrouping: false, signDisplay: 'negative' }));
    static readonly #percent = Function.memoize((self: Format) => new Intl.NumberFormat(self.locales, { style: 'percent', useGrouping: self.useGrouping, signDisplay: 'negative' }));
    static readonly #date = Function.memoize((self: Format) => new Intl.DateTimeFormat(self.locales, { dateStyle: self.dateStyle, timeStyle: self.timeStyle, timeZone: self.timeZone }));
    static readonly #relative = Function.memoize((self: Format) => new Intl.RelativeTimeFormat(self.locales, self.relativeNumeric === undefined ? undefined : { numeric: self.relativeNumeric }));
    static readonly #spans = Function.memoize((self: Format) => {
        const whole = new Intl.DurationFormat(self.locales, { style: self.durationStyle });
        return {
            whole,
            zero: self.durationStyle === 'digital' ? whole : new Intl.DurationFormat(self.locales, { style: self.durationStyle, millisecondsDisplay: 'always' }),
            tenths: new Intl.DurationFormat(self.locales, { style: self.durationStyle, milliseconds: 'numeric', fractionalDigits: 1 }),
        };
    });
    static readonly #caches = Function.memoize((_self: Format) => ({
        lists: new Map<Intl.ListFormatType, Intl.ListFormat>(),
        units: new Map<string, Map<Intl.NumberFormatOptions['unitDisplay'], Intl.NumberFormat>>(),
        bytes: new Map<ByteUnit, Intl.NumberFormat>(),
        names: new Map<Intl.DisplayNamesType, Intl.DisplayNames>(),
    }));

    // --- [FORMATTERS]

    readonly count = (amount: Amount, noun?: PluralNoun) => {
        const rendered = Format.#count(this).format(toNumeric(amount));
        return Option.match(Option.fromUndefinedOr(noun), {
            onNone: () => rendered,
            onSome: (forms) => {
                const category = Format.#plural(this).select(BigDecimal.isBigDecimal(amount) ? BigDecimal.toNumberUnsafe(amount) : Number(amount));
                return `${rendered} ${forms[category] ?? forms.other}`;
            },
        });
    };
    readonly numeral = (value: number | bigint, total: number | bigint = value) => {
        const format = Format.#numeral(this);
        const width = format.formatToParts(total).find(({ type }) => type === 'integer')?.value.length ?? 0;
        const zero = format.format(0);
        return format
            .formatToParts(value)
            .map(({ type, value: part }) => (type === 'integer' ? part.padStart(width, zero) : part))
            .join('');
    };
    readonly percent = (value: Amount) => Format.#percent(this).format(toNumeric(value));
    readonly unit = (value: Amount, unit: string, display: Intl.NumberFormatOptions['unitDisplay'] = 'narrow') =>
        Format.#caches(this)
            .units.getOrInsertComputed(unit, () => new Map())
            .getOrInsertComputed(display, (unitDisplay) => new Intl.NumberFormat(this.locales, { style: 'unit', unit, unitDisplay, ...DIGITS, useGrouping: this.useGrouping, signDisplay: 'negative' }))
            .format(toNumeric(value));
    readonly bytes = (size: ByteSize.ByteSize) => {
        const scaled = BigDecimal.abs(BigDecimal.fromBigInt(size));
        const digits = scaled.value.toString().length;
        const [unit, exp] = Array.findLast(BYTE_UNITS, (name, index) => {
            const power = index * 3;
            const reached = scaled.value >= 10n ** BigInt(power) || BigDecimal.isGreaterThanOrEqualTo(BigDecimal.round(scaled, { scale: this.byteDigits === undefined ? 6 - power : this.byteDigits - digits, mode: 'half-from-zero' }), BigDecimal.make(1n, -power));
            return reached ? Option.some([name, power] as const) : Option.none();
        }).pipe(Option.getOrElse(() => [BYTE_UNITS[0], 0] as const));
        const format = Format.#caches(this).bytes.getOrInsertComputed(unit, (kind) => new Intl.NumberFormat(this.locales, { style: 'unit', unit: kind, unitDisplay: 'narrow', maximumSignificantDigits: this.byteDigits, useGrouping: this.useGrouping, signDisplay: 'negative' }));
        return format.format(exp === 0 ? size : toNumeric(BigDecimal.make(size, exp)));
    };
    readonly list = (items: Iterable<string>, type: Intl.ListFormatType = this.listType ?? 'conjunction') =>
        Format.#caches(this)
            .lists.getOrInsertComputed(type, (kind) => new Intl.ListFormat(this.locales, { type: kind }))
            .format(items);
    readonly duration = (elapsed: Duration.Input | Temporal.Duration) => {
        const spans = Format.#spans(this);
        return isTemporalDuration(elapsed) ? formatTemporalDuration(elapsed, spans) : formatEffectDuration(Duration.fromInputUnsafe(elapsed), spans, Format.#count(this));
    };
    readonly relative = (offset: Duration.Input) => {
        const span = Duration.fromInputUnsafe(offset);
        const [initialUnit, initialTo, from] = relativeUnit(span);
        const raw = initialTo(span);
        return Number.isFinite(raw) ? formatFiniteRelative(raw, initialUnit, from, Format.#relative(this)) : Format.#count(this).format(raw);
    };
    readonly date = (value: Instant) => Format.#date(this).format(toTemporalOrMillis(value));
    readonly dateRange = (start: Instant, end: Instant) => Format.#date(this).formatRange(toTemporalOrMillis(start), toTemporalOrMillis(end));
    readonly displayName = (code: string, type: Intl.DisplayNamesType) => {
        const names = Format.#caches(this).names.getOrInsertComputed(type, (kind) => new Intl.DisplayNames(this.locales, { type: kind, fallback: 'none' }));
        return Result.try(() => names.of(code)).pipe(Result.getOrUndefined, Option.fromUndefinedOr);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTemporalDuration = (value: Duration.Input | Temporal.Duration): value is Temporal.Duration => typeof Temporal !== 'undefined' && value instanceof Temporal.Duration;
const formatBigDecimalNumeric = (value: BigDecimal.BigDecimal): number | Intl.StringNumericLiteral => {
    const text = BigDecimal.format(value);
    return isNumericLiteral(text) ? text : Number(text);
};
const toNumeric = (value: Amount): number | bigint | Intl.StringNumericLiteral => (BigDecimal.isBigDecimal(value) ? formatBigDecimalNumeric(value) : value);
const roundNanos = (nanos: bigint, scale: number) => BigDecimal.round(BigDecimal.make(nanos, scale), { scale: 0, mode: 'half-from-zero' }).value;
const formatFiniteNanos = (nanos: bigint, spans: { readonly whole: Intl.DurationFormat; readonly tenths: Intl.DurationFormat }): string =>
    Option.firstSomeOf([
        Option.liftPredicate(nanos, (value) => value > -1_000_000n && value < 1_000_000n).pipe(Option.map((value) => spans.whole.format({ microseconds: Number(value / 1000n), nanoseconds: Number(value % 1000n) }))),
        Option.liftPredicate(roundNanos(nanos, 6), (millis) => millis > -1000n && millis < 1000n).pipe(Option.map((millis) => spans.whole.format({ milliseconds: Number(millis) }))),
        Option.liftPredicate(roundNanos(nanos, 8), (tenths) => tenths > -600n && tenths < 600n).pipe(Option.map((tenths) => spans.tenths.format({ seconds: Number(tenths / 10n), milliseconds: Number((tenths % 10n) * 100n) }))),
    ]).pipe(
        Option.getOrElse(() => {
            const { days, hours, minutes, seconds } = Duration.parts(Duration.nanos(roundNanos(nanos, 9) * 1_000_000_000n));
            return spans.whole.format({ days, hours, minutes, seconds });
        }),
    );
const formatTemporalDuration = (elapsed: Temporal.Duration, spans: { readonly whole: Intl.DurationFormat; readonly zero: Intl.DurationFormat }) => (elapsed.blank ? spans.zero.format({ milliseconds: 0 }) : spans.whole.format(elapsed));
const formatFiniteRelative = (raw: number, initialUnit: Intl.RelativeTimeFormatUnit, from: (value: number) => Duration.Duration, formatter: Intl.RelativeTimeFormat) => {
    const rounded = raw < 0 ? -Math.round(-raw) : Math.round(raw);
    const next = rounded === 0 ? undefined : from(rounded);
    const [unit, to] = next === undefined ? [initialUnit, undefined] : relativeUnit(next);
    return formatter.format(to === undefined || next === undefined ? rounded : Math.round(to(next)), unit);
};
const formatEffectDuration = (span: Duration.Duration, spans: { readonly whole: Intl.DurationFormat; readonly zero: Intl.DurationFormat; readonly tenths: Intl.DurationFormat }, countFormat: Intl.NumberFormat): string => {
    const finite = () => (Duration.isZero(span) ? spans.zero.format({ milliseconds: 0 }) : formatFiniteNanos(Duration.toNanosUnsafe(span), spans));
    return Duration.isFinite(span) ? finite() : countFormat.format(Duration.toMillis(span));
};
const relativeUnit = (span: Duration.Duration) => Array.findFirst(RELATIVE_UNITS, ([, to]) => Math.abs(to(span)) >= 1).pipe(Option.getOrElse(() => Array.lastNonEmpty(RELATIVE_UNITS)));
const toTemporalOrMillis = (value: Instant): number | Intl.FormattableTemporalObject => (DateTime.isDateTime(value) ? DateTime.toEpochMillis(value) : value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
