import { Array, ByteSize, Data, DateTime, Duration, Effect, Function, Match, Option, Path, Record, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Noun = Readonly<Partial<Record<Intl.LDMLPluralRule, string>>> & { readonly other: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIST_TYPES = ['conjunction', 'disjunction', 'unit'] as const satisfies readonly Intl.ListFormatType[];
const AMBIGUOUS = /^\s|\s$|, |: |["\n]/u;
const DIGITS = { maximumFractionDigits: 2, maximumSignificantDigits: 3, roundingPriority: 'morePrecision' } as const satisfies Intl.NumberFormatOptions;
const BYTE_UNITS = [
    ['byte', 'B'],
    ['kilobyte', 'kB'],
    ['megabyte', 'MB'],
    ['gigabyte', 'GB'],
    ['terabyte', 'TB'],
    ['petabyte', 'PB'],
] as const;
const RELATIVE_UNITS = [
    ['week', Duration.toWeeks],
    ['day', Duration.toDays],
    ['hour', Duration.toHours],
    ['minute', Duration.toMinutes],
    ['second', Duration.toSeconds],
] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Format extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly useGrouping?: Intl.NumberFormatOptionsUseGrouping;
    readonly listType?: Intl.ListFormatType;
    readonly durationStyle?: Intl.DurationFormatStyle;
    readonly byteDigits?: number;
}> {
    static readonly quoted = (text: string) => (AMBIGUOUS.test(text) ? `"${text}"` : text);
    static readonly path = (url: string | URL) =>
        Path.Path.use((path) => path.fromFileUrl(new URL(url))).pipe(
            Effect.orElseSucceed(() => new URL(url).href),
            Effect.provide(Path.layer),
            Effect.runSync,
        );
    readonly #plural = new Intl.PluralRules(this.locales, DIGITS);
    readonly #count = new Intl.NumberFormat(this.locales, { ...DIGITS, useGrouping: this.useGrouping, signDisplay: 'negative' });
    readonly #numeral = new Intl.NumberFormat(this.locales, { useGrouping: false });
    readonly #lists = Record.map(Struct.Record(LIST_TYPES, this.locales), (locales, type) => new Intl.ListFormat(locales, { type }));
    readonly #bytes = Array.map(BYTE_UNITS, ([unit, symbol]) => ({ symbol, format: new Intl.NumberFormat(this.locales, { style: 'unit', unit, unitDisplay: 'narrow', maximumSignificantDigits: this.byteDigits }) }));
    readonly #relative = new Intl.RelativeTimeFormat(this.locales);
    readonly #spans = Function.memoize((intl: typeof Intl) => ({
        whole: new intl.DurationFormat(this.locales, { style: this.durationStyle }),
        tenths: new intl.DurationFormat(this.locales, { style: this.durationStyle, milliseconds: 'numeric', fractionalDigits: 1 }),
    }));
    readonly percent = new Intl.NumberFormat(this.locales, { style: 'percent' }).format;
    readonly date = DateTime.formatIntl(new Intl.DateTimeFormat(this.locales));
    readonly count = (amount: number, noun?: Noun) => [this.#count.format(amount), ...Array.fromNullishOr(noun).map((forms) => forms[this.#plural.select(amount)] ?? forms.other)].join(' ');
    readonly numeral = (value: number, total = value) => this.#numeral.format(value).padStart(this.#numeral.format(total).length, this.#numeral.format(0));
    readonly bytes = (size: ByteSize.ByteSize) => {
        const rounded = ByteSize.bytes(Number(ByteSize.toNumberUnsafe(size).toPrecision(this.byteDigits)));
        const { symbol, format } = Array.findLast(this.#bytes, (unit) => ByteSize.toUnit(rounded, unit.symbol) >= 1).pipe(Option.getOrElse(() => Array.headNonEmpty(this.#bytes)));
        return format.format(ByteSize.toUnit(size, symbol));
    };
    readonly list = (items: Iterable<string>, type: Intl.ListFormatType = this.listType ?? 'conjunction') => this.#lists[type].format(items);
    readonly duration = (elapsed: Duration.Input) => {
        const whole = Duration.millis(Math.round(Duration.toMillis(elapsed)));
        const { days, hours, minutes, seconds, millis } = Duration.parts(whole);
        const { whole: units, tenths } = this.#spans(Intl);
        return Match.value(whole).pipe(
            Match.when(
                () => Duration.toMillis(elapsed) < 1,
                () => `<${units.format({ milliseconds: 1 })}`,
            ),
            Match.when(Duration.isLessThan(Duration.seconds(1)), () => units.format({ milliseconds: millis })),
            Match.when(Duration.isLessThan(Duration.minutes(1)), () => tenths.format({ seconds, milliseconds: millis })),
            Match.orElse(() => units.format({ days, hours, minutes, seconds })),
        );
    };
    readonly relative = (offset: Duration.Duration) => {
        const [unit, amount] = Array.findFirst(RELATIVE_UNITS, ([, to]) => Math.abs(to(offset)) >= 1).pipe(Option.getOrElse(() => Array.lastNonEmpty<(typeof RELATIVE_UNITS)[number]>(RELATIVE_UNITS)));
        return this.#relative.format(Math.round(amount(offset)), unit);
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Format };
