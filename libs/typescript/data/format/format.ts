import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Match, MutableHashMap, Option, Predicate, type Record, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELATIVE_UNITS: Array.NonEmptyReadonlyArray<readonly [Intl.RelativeTimeFormatUnit, Duration.Duration]> = [
    ['year', Duration.days(365)],
    ['month', Duration.days(30)],
    ['week', Duration.weeks(1)],
    ['day', Duration.days(1)],
    ['hour', Duration.hours(1)],
    ['minute', Duration.minutes(1)],
    ['second', Duration.seconds(1)],
];
const DURATION_PRECISION: Array.NonEmptyReadonlyArray<readonly [Duration.Duration, Intl.DurationFormatOptions]> = [
    [Duration.nanos(1n), { secondsDisplay: 'always' }],
    [Duration.millis(1), {}],
    [Duration.seconds(1), { microseconds: 'numeric', fractionalDigits: 0 }],
    [Duration.minutes(1), { milliseconds: 'numeric', fractionalDigits: 1 }],
    [Duration.infinity, { milliseconds: 'numeric', fractionalDigits: 0 }],
];
const decodeNumericLiteral = Schema.decodeUnknownOption(Schema.TemplateLiteral([Schema.Finite]));
const cached = <Options, Formatter>(Make: new (locales: Intl.LocalesArgument, options: Options) => Formatter) => {
    const held = MutableHashMap.empty<[Intl.LocalesArgument, Options], Formatter>();
    return (locales: Intl.LocalesArgument, options: Options): Formatter =>
        held.pipe(
            MutableHashMap.get([locales, options]),
            Option.getOrElse(() => {
                const made = new Make(locales, options);
                MutableHashMap.set(held, [locales, options], made);
                return made;
            }),
        );
};
const FORMATTERS = {
    number: cached(Intl.NumberFormat),
    plural: cached(Intl.PluralRules),
    list: cached(Intl.ListFormat),
    duration: cached(Intl.DurationFormat),
    relativeTime: cached(Intl.RelativeTimeFormat),
    dateTime: cached(Intl.DateTimeFormat),
    displayNames: cached(Intl.DisplayNames),
};

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly numberFormat?: Intl.NumberFormatOptions;
    readonly listFormat?: Intl.ListFormatOptions;
    readonly durationFormat?: Intl.DurationFormatOptions;
    readonly relativeTimeFormat?: Intl.RelativeTimeFormatOptions;
    readonly dateTimeFormat?: Intl.DateTimeFormatOptions;
}> {
    // --- [OPERATIONS]

    number(amount: Amount, options: Intl.NumberFormatOptions = {}) {
        return this.#number(options).format(toNumeric(amount));
    }

    count(amount: Amount, noun: Partial<Record.ReadonlyRecord<Intl.LDMLPluralRule, string>> & { readonly other: string }) {
        return `${this.number(amount)} ${noun[FORMATTERS.plural(this.locales, this.#number({}).resolvedOptions()).select(Number(toNumeric(amount)))] ?? noun.other}`;
    }

    numeral(value: number | bigint, total: number | bigint = value) {
        return FORMATTERS.number(this.locales, {
            useGrouping: false,
            minimumIntegerDigits: FORMATTERS.number(this.locales, { useGrouping: false })
                .formatToParts(total)
                .find(({ type }) => type === 'integer')?.value.length,
        }).format(value);
    }

    bytes(size: ByteSize.ByteSize) {
        const exponent = Number(
            this.#number({ notation: 'engineering', numberingSystem: 'latn' })
                .formatToParts(size)
                .find(({ type }) => type === 'exponentInteger')?.value,
        );
        const reached = Array.take(['byte', 'kilobyte', 'megabyte', 'gigabyte', 'terabyte', 'petabyte'], exponent / 3 + 1);
        return this.number(BigDecimal.make(size, (reached.length - 1) * 3), { style: 'unit', unit: reached.at(-1), unitDisplay: 'narrow' });
    }

    list(items: Iterable<string>, type = this.listFormat?.type) {
        return FORMATTERS.list(this.locales, { ...this.listFormat, type }).format(items);
    }

    duration(elapsed: Duration.Input | Temporal.Duration): string {
        return Match.value(elapsed).pipe(
            Match.when(
                (value: Duration.Input | Temporal.Duration): value is Temporal.Duration => Predicate.hasProperty(value, 'blank') && !value.blank,
                (span) => FORMATTERS.duration(this.locales, this.durationFormat).format(span),
            ),
            Match.orElse((input) => {
                const span = Duration.fromInputUnsafe(input);
                const { days, hours, minutes, seconds, millis, nanos } = Duration.parts(span);
                return Array.findFirst(DURATION_PRECISION, ([below]) => span.pipe(Duration.abs, Duration.isLessThan(below))).pipe(
                    Option.map(([, options]) => FORMATTERS.duration(this.locales, { ...this.durationFormat, ...options }).format({ days, hours, minutes, seconds, milliseconds: millis, microseconds: Math.trunc(nanos / 1000), nanoseconds: nanos % 1000 })),
                    Option.getOrElse(() => this.number(Duration.toMillis(span))),
                );
            }),
        );
    }

    relative(offset: Duration.Input) {
        const millis = Duration.toMillis(offset);
        const nearest = roundToUnit(millis);
        const { unit, count } = roundToUnit(nearest.count * nearest.size);
        return Number.isFinite(millis) ? FORMATTERS.relativeTime(this.locales, this.relativeTimeFormat).format(count, unit) : this.number(millis);
    }

    date(start: Instant, end = start) {
        return FORMATTERS.dateTime(this.locales, this.dateTimeFormat).formatRange(toFormattable(start), toFormattable(end));
    }

    displayName(code: string, type: Intl.DisplayNamesType) {
        return Result.try(() => FORMATTERS.displayNames(this.locales, { type, fallback: 'none' }).of(code)).pipe(Result.getOrUndefined, Option.fromUndefinedOr);
    }

    #number(options: Intl.NumberFormatOptions) {
        return FORMATTERS.number(this.locales, { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision', signDisplay: 'negative', ...this.numberFormat, ...options });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toNumeric = (amount: Amount) =>
    BigDecimal.isBigDecimal(amount)
        ? amount.pipe(
              BigDecimal.format,
              decodeNumericLiteral,
              Option.getOrElse(() => BigDecimal.toNumberUnsafe(amount)),
          )
        : amount;
const roundToUnit = (millis: number) =>
    Array.findFirst(RELATIVE_UNITS, ([, size]) => Math.abs(millis) >= Duration.toMillis(size)).pipe(
        Option.getOrElse(() => Array.lastNonEmpty(RELATIVE_UNITS)),
        ([unit, size]) => ({ unit, count: Math.sign(millis) * Math.round(Math.abs(millis) / Duration.toMillis(size)), size: Duration.toMillis(size) }),
    );
const toFormattable = (value: Instant) => (DateTime.isDateTime(value) ? DateTime.toEpochMillis(value) : value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
