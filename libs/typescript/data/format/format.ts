import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Function, Option, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;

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
        bytes: new Map<(typeof BYTE_UNITS)[number], Intl.NumberFormat>(),
        names: new Map<Intl.DisplayNamesType, Intl.DisplayNames>(),
    }));

    readonly count = (amount: Amount, noun?: Readonly<Partial<Record<Intl.LDMLPluralRule, string>>> & { readonly other: string }) => {
        const rendered = Format.#count(this).format(toNumeric(amount));
        if (noun === undefined) {
            return rendered;
        }
        const category = Format.#plural(this).select(BigDecimal.isBigDecimal(amount) ? BigDecimal.toNumberUnsafe(amount) : Number(amount));
        return `${rendered} ${noun[category] ?? noun.other}`;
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
        if (typeof Temporal !== 'undefined' && elapsed instanceof Temporal.Duration) {
            return elapsed.blank ? spans.zero.format({ milliseconds: 0 }) : spans.whole.format(elapsed);
        }
        const span = Duration.fromInputUnsafe(elapsed);
        if (!Duration.isFinite(span)) {
            return Format.#count(this).format(Duration.toMillis(span));
        }
        if (Duration.isZero(span)) {
            return spans.zero.format({ milliseconds: 0 });
        }
        const nanos = Duration.toNanosUnsafe(span);
        if (nanos > -1_000_000n && nanos < 1_000_000n) {
            return spans.whole.format({ microseconds: Number(nanos / 1000n), nanoseconds: Number(nanos % 1000n) });
        }
        const millis = roundNanos(nanos, 6);
        if (millis > -1000n && millis < 1000n) {
            return spans.whole.format({ milliseconds: Number(millis) });
        }
        const tenths = roundNanos(nanos, 8);
        if (tenths > -600n && tenths < 600n) {
            return spans.tenths.format({ seconds: Number(tenths / 10n), milliseconds: Number((tenths % 10n) * 100n) });
        }
        const { days, hours, minutes, seconds } = Duration.parts(Duration.nanos(roundNanos(nanos, 9) * 1_000_000_000n));
        return spans.whole.format({ days, hours, minutes, seconds });
    };
    readonly relative = (offset: Duration.Input) => {
        const span = Duration.fromInputUnsafe(offset);
        const [initialUnit, initialTo, from] = relativeUnit(span);
        const raw = initialTo(span);
        if (!Number.isFinite(raw)) {
            return Format.#count(this).format(raw);
        }
        const rounded = raw < 0 ? -Math.round(-raw) : Math.round(raw);
        if (rounded === 0) {
            return Format.#relative(this).format(rounded, initialUnit);
        }
        const next = from(rounded);
        const [unit, to] = relativeUnit(next);
        return Format.#relative(this).format(Math.round(to(next)), unit);
    };
    readonly date = (value: Instant) => Format.#date(this).format(toTemporalOrMillis(value));
    readonly dateRange = (start: Instant, end: Instant) => Format.#date(this).formatRange(toTemporalOrMillis(start), toTemporalOrMillis(end));
    readonly displayName = (code: string, type: Intl.DisplayNamesType) => {
        const names = Format.#caches(this).names.getOrInsertComputed(type, (kind) => new Intl.DisplayNames(this.locales, { type: kind, fallback: 'none' }));
        return Result.try(() => names.of(code)).pipe(Result.getOrUndefined, Option.fromUndefinedOr);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toNumeric = (value: Amount): number | bigint | Intl.StringNumericLiteral => {
    if (!BigDecimal.isBigDecimal(value)) {
        return value;
    }
    const text = BigDecimal.format(value);
    return isNumericLiteral(text) ? text : Number(text);
};
const roundNanos = (nanos: bigint, scale: number) => BigDecimal.round(BigDecimal.make(nanos, scale), { scale: 0, mode: 'half-from-zero' }).value;
const relativeUnit = (span: Duration.Duration) => Array.findFirst(RELATIVE_UNITS, ([, to]) => Math.abs(to(span)) >= 1).pipe(Option.getOrElse(() => Array.lastNonEmpty(RELATIVE_UNITS)));
const toTemporalOrMillis = (value: Instant): number | Intl.FormattableTemporalObject => (DateTime.isDateTime(value) ? DateTime.toEpochMillis(value) : value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
