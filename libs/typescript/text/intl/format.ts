import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Function, Iterable, Match, MutableHashMap, Option, Predicate, type Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BYTE_UNITS = ['byte', 'kilobyte', 'megabyte', 'gigabyte', 'terabyte', 'petabyte'] as const;
const DIGIT_LIMITS = ['minimumFractionDigits', 'maximumFractionDigits', 'minimumSignificantDigits', 'maximumSignificantDigits', 'roundingIncrement', 'roundingPriority'] as const;

const DURATION_PRECISION: readonly { readonly below: Duration.Duration; readonly options: Intl.DurationFormatOptions }[] = [
    { below: Duration.nanos(1n), options: { secondsDisplay: 'always' } },
    { below: Duration.millis(1), options: {} },
    { below: Duration.seconds(1), options: { microseconds: 'numeric', fractionalDigits: 0 } },
    { below: Duration.minutes(1), options: { milliseconds: 'numeric', fractionalDigits: 1 } },
    { below: Duration.infinity, options: { milliseconds: 'numeric', fractionalDigits: 0 } },
];

const RELATIVE_UNITS: Array.NonEmptyReadonlyArray<{ readonly unit: Intl.RelativeTimeFormatUnit; readonly size: number }> = [
    { unit: 'year', size: Duration.toMillis(Duration.days(365)) },
    { unit: 'month', size: Duration.toMillis(Duration.days(365)) / 12 },
    { unit: 'week', size: Duration.toMillis(Duration.weeks(1)) },
    { unit: 'day', size: Duration.toMillis(Duration.days(1)) },
    { unit: 'hour', size: Duration.toMillis(Duration.hours(1)) },
    { unit: 'minute', size: Duration.toMillis(Duration.minutes(1)) },
    { unit: 'second', size: Duration.toMillis(Duration.seconds(1)) },
];

// --- [TYPES] ---------------------------------------------------------------------------

type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;
type PluralForms<A> = Partial<Record.ReadonlyRecord<Intl.LDMLPluralRule, A>> & { readonly other: A };

class Format extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly numberFormat?: Intl.NumberFormatOptions;
    readonly listFormat?: Intl.ListFormatOptions;
    readonly durationFormat?: Intl.DurationFormatOptions;
    readonly relativeTimeFormat?: Intl.RelativeTimeFormatOptions;
    readonly dateTimeFormat?: Intl.DateTimeFormatOptions;
}> {
    readonly #numbers = memoize((options?: Intl.NumberFormatOptions) => {
        const requested = { ...this.numberFormat, ...options };
        const limits = requested.style === 'currency' || DIGIT_LIMITS.some((limit) => requested[limit] !== undefined) ? {} : ({ maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision' } as const);
        return new Intl.NumberFormat(this.locales, { signDisplay: 'negative', ...limits, ...requested });
    });

    readonly #padded = memoize((minimumIntegerDigits: number | undefined) => new Intl.NumberFormat(this.locales, { useGrouping: false, minimumIntegerDigits }));
    readonly #plurals = memoize((type: Intl.PluralRuleType) => new Intl.PluralRules(this.locales, { ...this.#numbers(undefined).resolvedOptions(), type }));
    readonly #lists = memoize((options?: Intl.ListFormatOptions) => new Intl.ListFormat(this.locales, { ...this.listFormat, ...options }));
    readonly #durations = memoize((options?: Intl.DurationFormatOptions) => new Intl.DurationFormat(this.locales, options));
    readonly #offsets = memoize((options?: Intl.RelativeTimeFormatOptions) => new Intl.RelativeTimeFormat(this.locales, { ...this.relativeTimeFormat, ...options }));
    readonly #dates = memoize((options?: Intl.DateTimeFormatOptions) => new Intl.DateTimeFormat(this.locales, { ...this.dateTimeFormat, ...options }));
    readonly #names = memoize((type: Intl.DisplayNamesType) => new Intl.DisplayNames(this.locales, { type, fallback: 'none' }));

    static readonly of = Function.memoize((locale: Intl.Locale) => new Format({ locales: locale }));

    // --- [NUMBERS]

    number(amount: Amount, options?: Intl.NumberFormatOptions) {
        return this.#numbers(options).format(toNumeric(amount));
    }

    numberParts(amount: Amount, options?: Intl.NumberFormatOptions) {
        return this.#numbers(options).formatToParts(toNumeric(amount));
    }

    numberRange(low: Amount, high: Amount, options?: Intl.NumberFormatOptions) {
        return this.#numbers(options).formatRange(toNumeric(low), toNumeric(high));
    }

    plural<A>(amount: Amount, forms: PluralForms<A>, type: Intl.PluralRuleType = 'cardinal') {
        return forms[this.#plurals(type).select(Number(toNumeric(amount)))] ?? forms.other;
    }

    count(amount: Amount, noun: PluralForms<string>) {
        return `${this.number(amount)} ${this.plural(amount, noun)}`;
    }

    paddedNumber(value: number | bigint, total: number | bigint = value) {
        const integerDigits =
            this.#padded(undefined)
                .formatToParts(total)
                .find(({ type }) => type === 'integer')?.value ?? '0';
        return this.#padded(Iterable.size(integerDigits)).format(value);
    }

    bytes(size: ByteSize.ByteSize, options?: Intl.NumberFormatOptions) {
        const exponent = this.numberParts(size, { ...options, style: 'decimal', notation: 'engineering', numberingSystem: 'latn' }).find(({ type }) => type === 'exponentInteger')?.value;
        const reachedUnits = Array.take(BYTE_UNITS, Number(exponent) / 3 + 1);
        return this.number(BigDecimal.make(size, (reachedUnits.length - 1) * 3), { style: 'unit', unit: reachedUnits.at(-1), unitDisplay: 'narrow', ...options });
    }

    // --- [TIMES]

    duration(elapsed: Duration.Input | Temporal.Duration, options?: Intl.DurationFormatOptions): string {
        return Match.value(elapsed).pipe(
            Match.when(
                (span: Duration.Input | Temporal.Duration): span is Temporal.Duration => Predicate.hasProperty(span, 'blank') && !span.blank,
                (span) => this.#durations({ ...this.durationFormat, ...options }).format(span),
            ),
            Match.orElse((input) => {
                const span = Duration.fromInputUnsafe(input);
                const { days, hours, minutes, seconds, millis, nanos } = Duration.parts(span);
                return Array.findFirst(DURATION_PRECISION, ({ below }) => Duration.isLessThan(Duration.abs(span), below)).pipe(
                    Option.map((precision) => this.#durations({ ...precision.options, ...this.durationFormat, ...options }).format({ days, hours, minutes, seconds, milliseconds: millis, microseconds: Math.trunc(nanos / 1000), nanoseconds: nanos % 1000 })),
                    Option.getOrElse(() => this.number(Duration.toMillis(span))),
                );
            }),
        );
    }

    relativeTime(offset: Duration.Input, options?: Intl.RelativeTimeFormatOptions) {
        const millis = Duration.toMillis(offset);
        const nearest = roundToUnit(millis);
        const { unit, count } = roundToUnit(nearest.count * nearest.size);
        return Number.isFinite(millis) ? this.#offsets(options).format(count, unit) : this.number(millis);
    }

    date(instant: Instant, options?: Intl.DateTimeFormatOptions) {
        return this.#datesIn(instant, options).format(toFormattable(instant));
    }

    dateParts(instant: Instant, options?: Intl.DateTimeFormatOptions) {
        return this.#datesIn(instant, options).formatToParts(toFormattable(instant));
    }

    dateRange(start: Instant, end: Instant, options?: Intl.DateTimeFormatOptions) {
        return this.#datesIn(start, options).formatRange(toFormattable(start), toFormattable(end));
    }

    dateOptions(options?: Intl.DateTimeFormatOptions) {
        return this.#dates(options).resolvedOptions();
    }

    #datesIn(instant: Instant, options?: Intl.DateTimeFormatOptions) {
        return this.#dates(DateTime.isDateTime(instant) && DateTime.isZoned(instant) ? { timeZone: DateTime.zoneToString(instant.zone), ...this.dateTimeFormat, ...options } : options);
    }

    // --- [WORDS]

    displayName(code: string, type: Intl.DisplayNamesType) {
        return Option.liftThrowable(() => this.#names(type).of(code))().pipe(Option.flatMap(Option.fromUndefinedOr));
    }

    list(items: Iterable<string>, options?: Intl.ListFormatOptions) {
        return this.#lists(options).format(items);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const memoize = <Options, Formatter>(make: (options: Options) => Formatter) => {
    const formatters = MutableHashMap.empty<Options, Formatter>();
    return (options: Options) =>
        MutableHashMap.get(formatters, options).pipe(
            Option.getOrElse(() => {
                const formatter = make(options);
                MutableHashMap.set(formatters, options, formatter);
                return formatter;
            }),
        );
};

const decodeNumericLiteral = Schema.decodeUnknownOption(Schema.TemplateLiteral([Schema.Finite]));

const toNumeric = (amount: Amount) =>
    BigDecimal.isBigDecimal(amount)
        ? amount.pipe(
              BigDecimal.format,
              decodeNumericLiteral,
              Option.getOrElse(() => BigDecimal.toNumberUnsafe(amount)),
          )
        : amount;

const roundToUnit = (millis: number) =>
    Array.findFirst(RELATIVE_UNITS, ({ size }) => Math.abs(millis) >= size).pipe(
        Option.getOrElse(() => Array.lastNonEmpty(RELATIVE_UNITS)),
        ({ unit, size }) => ({ unit, count: Math.sign(millis) * Math.round(Math.abs(millis) / size), size }),
    );

const toFormattable = (value: Instant) => (DateTime.isDateTime(value) ? DateTime.toEpochMillis(value) : value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
