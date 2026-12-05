import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Function, Match, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Noun = Readonly<Partial<Record<Intl.LDMLPluralRule, string>>> & { readonly other: string };
type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIGITS = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision' } as const satisfies Intl.NumberFormatOptions;
const BYTE_UNITS: Array.NonEmptyReadonlyArray<readonly [string, number]> = [
    ['byte', 0],
    ['kilobyte', 3],
    ['megabyte', 6],
    ['gigabyte', 9],
    ['terabyte', 12],
    ['petabyte', 15],
];
const RELATIVE_UNITS: Array.NonEmptyReadonlyArray<readonly [Intl.RelativeTimeFormatUnit, (span: Duration.Duration) => number]> = [
    ['year', (span: Duration.Duration) => Duration.toDays(span) / 365],
    ['month', (span: Duration.Duration) => Duration.toDays(span) / 30],
    ['week', Duration.toWeeks],
    ['day', Duration.toDays],
    ['hour', Duration.toHours],
    ['minute', Duration.toMinutes],
    ['second', Duration.toSeconds],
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
    static readonly #numeral = Function.memoize((self: Format) => new Intl.NumberFormat(self.locales, { useGrouping: false }));
    static readonly #percent = Function.memoize((self: Format) => new Intl.NumberFormat(self.locales, { style: 'percent' }));
    static readonly #date = Function.memoize((self: Format) => new Intl.DateTimeFormat(self.locales, { dateStyle: self.dateStyle, timeStyle: self.timeStyle, timeZone: self.timeZone }));
    static readonly #relative = Function.memoize((self: Format) => new Intl.RelativeTimeFormat(self.locales, self.relativeNumeric === undefined ? undefined : { numeric: self.relativeNumeric }));
    static readonly #spans = Function.memoize((self: Format) => ({
        whole: new Intl.DurationFormat(self.locales, { style: self.durationStyle }),
        zero: new Intl.DurationFormat(self.locales, { style: self.durationStyle, millisecondsDisplay: 'always' }),
        tenths: new Intl.DurationFormat(self.locales, { style: self.durationStyle, milliseconds: 'numeric', fractionalDigits: 1 }),
    }));
    static readonly #caches = Function.memoize((_self: Format) => ({
        lists: new Map<Intl.ListFormatType, Intl.ListFormat>(),
        units: new Map<string, Intl.NumberFormat>(),
        names: new Map<Intl.DisplayNamesType, Intl.DisplayNames>(),
    }));

    readonly count = (amount: Amount, noun?: Noun) => {
        const rendered = Format.#count(this).format(toNumeric(amount));
        if (noun === undefined) {
            return rendered;
        }
        const category = Format.#plural(this).select(BigDecimal.isBigDecimal(amount) ? Number(BigDecimal.format(amount)) : Number(amount));
        return `${rendered} ${noun[category] ?? noun.other}`;
    };
    readonly numeral = (value: number | bigint, total: number | bigint = value) => {
        const format = Format.#numeral(this);
        return format.format(value).padStart(format.format(total).length, format.format(0));
    };
    readonly percent = (value: Amount) => Format.#percent(this).format(toNumeric(value));
    readonly unit = (value: Amount, unit: string, display: Intl.NumberFormatOptions['unitDisplay'] = 'narrow') =>
        Format.#caches(this)
            .units.getOrInsertComputed(`${unit}:${display}`, () => new Intl.NumberFormat(this.locales, { style: 'unit', unit, unitDisplay: display, ...DIGITS }))
            .format(toNumeric(value));
    readonly bytes = (size: ByteSize.ByteSize) => {
        const effective = roundByteSize(size, this.byteDigits);
        const [unit, exp] = Array.findLast(BYTE_UNITS, ([, power]) => effective >= 10n ** BigInt(power)).pipe(Option.getOrElse(() => Array.headNonEmpty(BYTE_UNITS)));
        const format = Format.#caches(this).units.getOrInsertComputed(`bytes:${unit}`, () => new Intl.NumberFormat(this.locales, { style: 'unit', unit, unitDisplay: 'narrow', maximumSignificantDigits: this.byteDigits }));
        return format.format(exp === 0 ? size : toNumeric(BigDecimal.make(size, exp)));
    };
    readonly list = (items: Iterable<string>, type: Intl.ListFormatType = this.listType ?? 'conjunction') =>
        Format.#caches(this)
            .lists.getOrInsertComputed(type, (kind) => new Intl.ListFormat(this.locales, { type: kind }))
            .format(items);
    readonly duration = (elapsed: Duration.Input | Temporal.Duration) => {
        const spans = Format.#spans(this);
        if (typeof Temporal !== 'undefined' && elapsed instanceof Temporal.Duration) {
            return spans.whole.format(elapsed);
        }
        const span = Duration.fromInputUnsafe(elapsed);
        if (!Duration.isFinite(span)) {
            return Format.#count(this).format(Duration.isNegative(span) ? Number.NEGATIVE_INFINITY : Number.POSITIVE_INFINITY);
        }
        if (Duration.isZero(span)) {
            return spans.zero.format({ milliseconds: 0 });
        }
        const nanos = Duration.toNanosUnsafe(span);
        if (nanos > -1_000_000n && nanos < 1_000_000n) {
            return spans.whole.format({ microseconds: Number(nanos / 1000n), nanoseconds: Number(nanos % 1000n) });
        }
        return span.pipe(
            Duration.abs,
            Match.value,
            Match.when(Duration.isLessThan(Duration.seconds(1)), () => spans.whole.format({ milliseconds: Math.round(Duration.toMillis(span)) })),
            Match.when(Duration.isLessThan(Duration.minutes(1)), () => {
                const { seconds, millis } = Duration.parts(Duration.millis(Math.round(Duration.toMillis(span))));
                return spans.tenths.format({ seconds, milliseconds: millis });
            }),
            Match.orElse(() => {
                const { days, hours, minutes, seconds } = Duration.parts(Duration.seconds(Math.round(Duration.toSeconds(span))));
                return spans.whole.format({ days, hours, minutes, seconds });
            }),
        );
    };
    readonly relative = (offset: Duration.Input) => {
        const span = Duration.fromInputUnsafe(offset);
        const [unit, amount] = Array.findFirst(RELATIVE_UNITS, ([, to]) => Math.abs(to(span)) >= 1).pipe(Option.getOrElse(() => Array.lastNonEmpty(RELATIVE_UNITS)));
        return Format.#relative(this).format(Math.round(amount(span)), unit);
    };
    readonly date = (value: Instant) => Format.#date(this).format(toTemporalOrMillis(value));
    readonly dateRange = (start: Instant, end: Instant) => Format.#date(this).formatRange(toTemporalOrMillis(start), toTemporalOrMillis(end));
    readonly displayName = (code: string, type: Intl.DisplayNamesType) =>
        Option.fromUndefinedOr(
            Format.#caches(this)
                .names.getOrInsertComputed(type, (kind) => new Intl.DisplayNames(this.locales, { type: kind }))
                .of(code),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toNumeric = (value: Amount): number | bigint | Intl.StringNumericLiteral => {
    if (!BigDecimal.isBigDecimal(value)) {
        return value;
    }
    const text = BigDecimal.format(value);
    return isNumericLiteral(text) ? text : Number(text);
};
const roundByteSize = (size: ByteSize.ByteSize, significantDigits: number | undefined): bigint => {
    if (size === 0n || significantDigits === undefined) {
        return size;
    }
    const digits = size.toString().length;
    if (digits <= significantDigits) {
        return size;
    }
    const factor = 10n ** BigInt(digits - significantDigits);
    return ((size * 2n + factor) / (factor * 2n)) * factor;
};
const toTemporalOrMillis = (value: Instant): number | Intl.FormattableTemporalObject => (DateTime.isDateTime(value) ? DateTime.toEpochMillis(value) : value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
