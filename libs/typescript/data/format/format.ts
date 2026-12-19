import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Function, Iterable, Match, Option, Predicate, type Record, Result, Schema, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RELATIVE_UNITS = Array.map(
    [
        ['year', Duration.days(365)],
        ['month', Duration.days(30)],
        ['week', Duration.weeks(1)],
        ['day', Duration.days(1)],
        ['hour', Duration.hours(1)],
        ['minute', Duration.minutes(1)],
        ['second', Duration.seconds(1)],
    ] as const,
    ([unit, size]) => [unit, Duration.toMillis(size)] as const,
);
const DURATION_PRECISION = [
    [Duration.nanos(1n), { secondsDisplay: 'always' }],
    [Duration.millis(1), {}],
    [Duration.seconds(1), { microseconds: 'numeric', fractionalDigits: 0 }],
    [Duration.minutes(1), { milliseconds: 'numeric', fractionalDigits: 1 }],
    [Duration.infinity, { milliseconds: 'numeric', fractionalDigits: 0 }],
] as const satisfies Array.NonEmptyReadonlyArray<readonly [Duration.Duration, Intl.DurationFormatOptions]>;
const decodeNumericLiteral = Schema.decodeUnknownOption(Schema.TemplateLiteral([Schema.Finite]));

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly numberFormat?: Intl.NumberFormatOptions;
    readonly listFormat?: Intl.ListFormatOptions;
    readonly durationFormat?: Intl.DurationFormatOptions;
    readonly relativeTimeFormat?: Intl.RelativeTimeFormatOptions;
    readonly dateTimeFormat?: Intl.DateTimeFormatOptions;
}> {
    // --- [FORMATTERS]

    static readonly #defaultNumber = Function.memoize((format: Format) => format.#number());
    static readonly #plural = Function.memoize((format: Format) => new Intl.PluralRules(format.locales, Format.#defaultNumber(format).resolvedOptions()));
    static readonly #ungrouped = Function.memoize(({ locales }: Format) => new Intl.NumberFormat(locales, { useGrouping: false }));
    static readonly #relative = Function.memoize(({ locales, relativeTimeFormat }: Format) => new Intl.RelativeTimeFormat(locales, relativeTimeFormat));
    static readonly #date = Function.memoize(({ locales, dateTimeFormat }: Format) => new Intl.DateTimeFormat(locales, dateTimeFormat));
    readonly #durations = Function.memoize((options: Intl.DurationFormatOptions) => new Intl.DurationFormat(this.locales, { ...this.durationFormat, ...options }));

    // --- [OPERATIONS]

    number(amount: Amount, options?: Intl.NumberFormatOptions) {
        return (options === undefined ? Format.#defaultNumber(this) : this.#number(options)).format(toNumeric(amount));
    }

    count(amount: Amount, noun: Partial<Record.ReadonlyRecord<Intl.LDMLPluralRule, string>> & { readonly other: string }) {
        return `${this.number(amount)} ${noun[Format.#plural(this).select(Number(toNumeric(amount)))] ?? noun.other}`;
    }

    numeral(value: number | bigint, total: number | bigint = value) {
        return new Intl.NumberFormat(this.locales, {
            useGrouping: false,
            minimumIntegerDigits: UndefinedOr.map(
                Format.#ungrouped(this)
                    .formatToParts(total)
                    .find(({ type }) => type === 'integer'),
                (part) => Iterable.size(part.value),
            ),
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
        return new Intl.ListFormat(this.locales, { ...this.listFormat, type }).format(items);
    }

    duration(elapsed: Duration.Input | Temporal.Duration): string {
        return Match.value(elapsed).pipe(
            Match.when(
                (value: Duration.Input | Temporal.Duration): value is Temporal.Duration => Predicate.hasProperty(value, 'blank') && !value.blank,
                (span) => new Intl.DurationFormat(this.locales, this.durationFormat).format(span),
            ),
            Match.orElse((input) => {
                const span = Duration.fromInputUnsafe(input);
                const { days, hours, minutes, seconds, millis, nanos } = Duration.parts(span);
                const absolute = Duration.abs(span);
                return Array.findFirst(DURATION_PRECISION, ([below]) => Duration.isLessThan(absolute, below)).pipe(
                    Option.map(([, options]) => this.#durations(options).format({ days, hours, minutes, seconds, milliseconds: millis, microseconds: Math.trunc(nanos / 1000), nanoseconds: nanos % 1000 })),
                    Option.getOrElse(() => this.number(Duration.toMillis(span))),
                );
            }),
        );
    }

    relative(offset: Duration.Input) {
        const millis = Duration.toMillis(offset);
        const nearest = roundToUnit(millis);
        const { unit, count } = roundToUnit(nearest.count * nearest.size);
        return Number.isFinite(millis) ? Format.#relative(this).format(count, unit) : this.number(millis);
    }

    date(start: Instant, end = start) {
        return Format.#date(this).formatRange(toFormattable(start), toFormattable(end));
    }

    displayName(code: string, type: Intl.DisplayNamesType) {
        return Result.try(() => new Intl.DisplayNames(this.locales, { type, fallback: 'none' }).of(code)).pipe(Result.getOrUndefined, Option.fromUndefinedOr);
    }

    #number(options?: Intl.NumberFormatOptions) {
        return new Intl.NumberFormat(this.locales, { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision', signDisplay: 'negative', ...this.numberFormat, ...options });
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
    Array.findFirst(RELATIVE_UNITS, ([, size]) => Math.abs(millis) >= size).pipe(
        Option.getOrElse(() => Array.lastNonEmpty(RELATIVE_UNITS)),
        ([unit, size]) => ({ unit, count: Math.sign(millis) * Math.round(Math.abs(millis) / size), size }),
    );
const toFormattable = (value: Instant) => (DateTime.isDateTime(value) ? DateTime.toEpochMillis(value) : value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
