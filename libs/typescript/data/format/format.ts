import { Array, BigDecimal, type ByteSize, Data, DateTime, Duration, Match, MutableHashMap, Option, pipe, Predicate, type Record, Result, Schema, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Amount = number | bigint | BigDecimal.BigDecimal;
type Instant = DateTime.DateTime | Intl.FormattableTemporalObject;

// --- [CONSTANTS] -----------------------------------------------------------------------

const NUMBER_FORMAT = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision', signDisplay: 'negative' } as const satisfies Intl.NumberFormatOptions;
const PLURAL_PERIOD = BigDecimal.fromBigInt(1_000_000n);
const BYTE_UNITS = ['byte', 'kilobyte', 'megabyte', 'gigabyte', 'terabyte', 'petabyte'] as const;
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
    readonly count = (amount: Amount, noun?: Partial<Record.ReadonlyRecord<Intl.LDMLPluralRule, string>> & { readonly other: string }) => {
        const formatter = this.#number({});
        const numeral = formatter.format(toNumeric(amount));
        return UndefinedOr.match(noun, {
            onUndefined: () => numeral,
            onDefined: (forms) => {
                const operand = Match.value(amount).pipe(
                    Match.when(Predicate.isNumber, (value) => value),
                    Match.orElse((exact) => pipe(Predicate.isBigInt(exact) ? BigDecimal.fromBigInt(exact) : exact, BigDecimal.abs, (magnitude) => BigDecimal.min(magnitude, BigDecimal.sum(PLURAL_PERIOD, BigDecimal.remainderUnsafe(magnitude, PLURAL_PERIOD))), BigDecimal.toNumberUnsafe)),
                );
                return `${numeral} ${forms[FORMATTERS.plural(this.locales, formatter.resolvedOptions()).select(operand)] ?? forms.other}`;
            },
        });
    };
    readonly numeral = (value: number | bigint, total: number | bigint = value) => {
        const formatter = FORMATTERS.number(this.locales, { useGrouping: false });
        const width = formatter.formatToParts(total).find(({ type }) => type === 'integer')?.value.length ?? 0;
        return formatter
            .formatToParts(value)
            .map(({ type, value: part }) => (type === 'integer' ? part.padStart(width, formatter.format(0)) : part))
            .join('');
    };
    readonly percent = (value: Amount) => this.#number({ style: 'percent' }).format(toNumeric(value));
    readonly unit = (value: Amount, unit: string, unitDisplay: Intl.NumberFormatOptions['unitDisplay'] = 'narrow') => this.#number({ style: 'unit', unit, unitDisplay }).format(toNumeric(value));
    readonly bytes = (size: ByteSize.ByteSize) => {
        const exponent = Number(
            this.#number({ notation: 'engineering', numberingSystem: 'latn' })
                .formatToParts(size)
                .find(({ type }) => type === 'exponentInteger')?.value,
        );
        const index = Math.min(exponent / 3, BYTE_UNITS.length - 1);
        return this.unit(BigDecimal.make(size, index * 3), Array.getUnsafe(BYTE_UNITS, index));
    };
    readonly list = (items: Iterable<string>, type = this.listFormat?.type) => FORMATTERS.list(this.locales, { ...this.listFormat, type }).format(items);
    readonly duration = (elapsed: Duration.Input | Temporal.Duration): string =>
        Match.value(elapsed).pipe(
            Match.when(
                (value: Duration.Input | Temporal.Duration): value is Temporal.Duration => typeof Temporal !== 'undefined' && value instanceof Temporal.Duration && !value.blank,
                (span) => FORMATTERS.duration(this.locales, this.durationFormat).format(span),
            ),
            Match.orElse((input) => {
                const span = Duration.fromInputUnsafe(input);
                const { days, hours, minutes, seconds, millis, nanos } = Duration.parts(span);
                return Option.match(
                    Array.findFirst(DURATION_PRECISION, ([below]) => span.pipe(Duration.abs, Duration.isLessThan(below))),
                    {
                        onNone: () => this.count(Duration.toMillis(span)),
                        onSome: ([, options]) => FORMATTERS.duration(this.locales, { ...this.durationFormat, ...options }).format({ days, hours, minutes, seconds, milliseconds: millis, microseconds: Math.trunc(nanos / 1000), nanoseconds: nanos % 1000 }),
                    },
                );
            }),
        );
    readonly relative = (offset: Duration.Input) => {
        const millis = Duration.toMillis(offset);
        const nearest = roundToUnit(millis);
        const { unit, count } = roundToUnit(nearest.count * nearest.size);
        return Number.isFinite(millis) ? FORMATTERS.relativeTime(this.locales, this.relativeTimeFormat).format(count, unit) : this.count(millis);
    };
    readonly date = (value: Instant) => FORMATTERS.dateTime(this.locales, this.dateTimeFormat).format(toFormattable(value));
    readonly dateRange = (start: Instant, end: Instant) => FORMATTERS.dateTime(this.locales, this.dateTimeFormat).formatRange(toFormattable(start), toFormattable(end));
    readonly displayName = (code: string, type: Intl.DisplayNamesType) => Result.try(() => FORMATTERS.displayNames(this.locales, { type, fallback: 'none' }).of(code)).pipe(Result.getOrUndefined, Option.fromUndefinedOr);

    #number(options: Intl.NumberFormatOptions) {
        return FORMATTERS.number(this.locales, { ...NUMBER_FORMAT, ...this.numberFormat, ...options });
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
