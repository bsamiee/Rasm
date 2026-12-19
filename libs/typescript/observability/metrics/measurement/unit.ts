import { ByteSize, Duration, Formatter, Function, Number, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { MetricsError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type TimeUnit = typeof Time.Type;
type DataUnit = typeof Data.Type;
type FrequencyUnit = typeof Frequency.Type;
type RatioUnit = typeof Ratio.Type;
type AtomicUnit = typeof Atomic.Type;
type ConvertibleUnit = TimeUnit | DataUnit | FrequencyUnit | RatioUnit;
type Unit = typeof Unit.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const UCUM_MAX_LENGTH = 63;
const COUNT_PATTERN = /^\{[[!-~]--[\{\}]]{1,61}\}$/v;
const RATE_PATTERN = /^[[!-~]--\/]{1,61}\/[[!-~]--\/]{1,61}$/v;

const TIME_UNITS = {
    ns: {
        scale: 1000 ** 0,
        fromDuration: (duration: Duration.Duration): number => Option.match(Duration.toNanos(duration), { onSome: Number.Number, onNone: () => Duration.toSeconds(duration) }),
        toDuration: (value: number): Duration.Duration => (Number.Number.isSafeInteger(value) ? Duration.nanos(BigInt(value)) : Duration.seconds(value / 1000 ** 3)),
    },
    us: { scale: 1000 ** 1, fromDuration: Duration.toMicros, toDuration: (value: number): Duration.Duration => (Number.Number.isSafeInteger(value) ? Duration.micros(BigInt(value)) : Duration.millis(value / 1000)) },
    ms: { scale: 1000 ** 2, fromDuration: Duration.toMillis, toDuration: Duration.millis },
    s: { scale: 1000 ** 3, fromDuration: Duration.toSeconds, toDuration: Duration.seconds },
    min: { scale: 60 * 1000 ** 3, fromDuration: Duration.toMinutes, toDuration: Duration.minutes },
    h: { scale: 60 * 60 * 1000 ** 3, fromDuration: Duration.toHours, toDuration: Duration.hours },
    d: { scale: 24 * 60 * 60 * 1000 ** 3, fromDuration: Duration.toDays, toDuration: Duration.days },
} as const;

const TIME_SCALES = Record.map(TIME_UNITS, ({ scale }) => scale);

const DATA_UNITS = {
    By: { unit: 'B', make: ByteSize.bytes },
    kBy: { unit: 'kB', make: ByteSize.kilobytes },
    MBy: { unit: 'MB', make: ByteSize.megabytes },
    GBy: { unit: 'GB', make: ByteSize.gigabytes },
    TBy: { unit: 'TB', make: ByteSize.terabytes },
    PBy: { unit: 'PB', make: ByteSize.petabytes },
    EBy: { unit: 'EB', make: ByteSize.exabytes },
    ZBy: { unit: 'ZB', make: ByteSize.zettabytes },
    YBy: { unit: 'YB', make: ByteSize.yottabytes },
    RBy: { unit: 'RB', make: ByteSize.ronnabytes },
    QBy: { unit: 'QB', make: ByteSize.quettabytes },
    KiBy: { unit: 'KiB', make: ByteSize.kibibytes },
    MiBy: { unit: 'MiB', make: ByteSize.mebibytes },
    GiBy: { unit: 'GiB', make: ByteSize.gibibytes },
    TiBy: { unit: 'TiB', make: ByteSize.tebibytes },
    PiBy: { unit: 'PiB', make: ByteSize.pebibytes },
    EiBy: { unit: 'EiB', make: ByteSize.exbibytes },
    ZiBy: { unit: 'ZiB', make: ByteSize.zebibytes },
    YiBy: { unit: 'YiB', make: ByteSize.yobibytes },
} as const satisfies Record.ReadonlyRecord<string, { readonly unit: ByteSize.Unit; readonly make: (value: number | bigint) => ByteSize.ByteSize }>;

const DATA_FACTORS = Record.map(DATA_UNITS, ({ make }) => ByteSize.toBigInt(make(1n)));

const FREQUENCY_SCALES = { Hz: 1000 ** 0, kHz: 1000 ** 1, MHz: 1000 ** 2, GHz: 1000 ** 3 } as const;

const RATIO_SCALES = { '1': 100, '%': 1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Time = Schema.Literals(Struct.keys(TIME_UNITS));
const Data = Schema.Literals(Struct.keys(DATA_UNITS));
const Frequency = Schema.Literals(Struct.keys(FREQUENCY_SCALES));
const Ratio = Schema.Literals(Struct.keys(RATIO_SCALES));
const Count = Schema.TemplateLiteral(['{', Schema.String, '}']).check(Schema.isPattern(COUNT_PATTERN)).pipe(Schema.brand('Count'));
const Atomic = Schema.Union([Time, Data, Frequency, Ratio, Count]);
const isAtomic = Schema.is(Atomic);
const Rate = Schema.TemplateLiteral([Schema.String, '/', Schema.String])
    .check(
        Schema.isMaxLength(UCUM_MAX_LENGTH),
        Schema.isPattern(RATE_PATTERN),
        Schema.makeFilter((value) => {
            const [numerator, denominator] = value.split('/');
            return numerator !== undefined && denominator !== undefined && isAtomic(numerator) && isAtomic(denominator);
        }),
    )
    .pipe(Schema.brand('Rate'));
const UnitSchema = Schema.Union([Time, Data, Frequency, Ratio, Count, Rate]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTime = Schema.is(Time);
const isData = Schema.is(Data);
const isFrequency = Schema.is(Frequency);
const isRatio = Schema.is(Ratio);
const decodeCount = Schema.decodeResult(Count);
const decodeRate = Schema.decodeResult(Rate);
const decodeUnit = Schema.decodeUnknownResult(UnitSchema);

const scaleConvert = <K extends string>(scales: Record.ReadonlyRecord<K, number>, value: number, from: K, to: K): number => {
    const fromScale = scales[from];
    const toScale = scales[to];
    return fromScale >= toScale ? value * (fromScale / toScale) : value / (toScale / fromScale);
};

const tryMakeByteSize = Option.liftThrowable((value: number | bigint, from: DataUnit): ByteSize.ByteSize => DATA_UNITS[from].make(Predicate.isNumber(value) && Number.Number.isSafeInteger(value) && value >= 0 ? BigInt(value) : value));

const Unit = Object.assign(UnitSchema, {
    Time,
    Data,
    Frequency,
    Ratio,
    Count,
    Rate,
    count: (entity: string): typeof Count.Type => Result.getOrThrow(decodeCount(`{${entity}}`).pipe(Result.mapError((error) => MetricsError.of({ _tag: 'InvalidUnit' }, entity, error)))),
    rate: (numerator: AtomicUnit, denominator: AtomicUnit): typeof Rate.Type => Result.getOrThrow(decodeRate(`${numerator}/${denominator}`).pipe(Result.mapError((error) => MetricsError.of({ _tag: 'InvalidUnit' }, `${numerator}/${denominator}`, error)))),
    decode: (input: unknown): Result.Result<typeof UnitSchema.Type, MetricsError> => decodeUnit(input).pipe(Result.mapError((error) => MetricsError.of({ _tag: 'InvalidUnit' }, Formatter.format(input), error))),
    symbol: (unit: typeof UnitSchema.Type): string => unit,
    convert: Function.identity<{ (value: number, from: TimeUnit, to: TimeUnit): number; (value: number, from: DataUnit, to: DataUnit): number; (value: number, from: FrequencyUnit, to: FrequencyUnit): number; (value: number, from: RatioUnit, to: RatioUnit): number }>(
        (value: number, from: ConvertibleUnit, to: ConvertibleUnit): number =>
            (from === to ? value : undefined) ??
            (isTime(from) && isTime(to) ? scaleConvert(TIME_SCALES, value, from, to) : undefined) ??
            UndefinedOr.map(isData(from) && isData(to) ? ([from, to] as const) : undefined, ([source, target]) => {
                const fromFactor = DATA_FACTORS[source];
                const toFactor = DATA_FACTORS[target];
                return (
                    (fromFactor >= toFactor && fromFactor % toFactor === 0n ? value * Number.Number(fromFactor / toFactor) : undefined) ??
                    (toFactor > fromFactor && toFactor % fromFactor === 0n ? value / Number.Number(toFactor / fromFactor) : undefined) ??
                    value * ByteSize.toUnit(DATA_UNITS[source].make(1n), DATA_UNITS[target].unit)
                );
            }) ??
            (isFrequency(from) && isFrequency(to) ? scaleConvert(FREQUENCY_SCALES, value, from, to) : undefined) ??
            (isRatio(from) && isRatio(to) ? scaleConvert(RATIO_SCALES, value, from, to) : undefined) ??
            Number.Number.NaN,
    ),
    fromDuration: (duration: Duration.Duration, target: TimeUnit): number => TIME_UNITS[target].fromDuration(duration),
    toDuration: (value: number, from: TimeUnit): Duration.Duration => TIME_UNITS[from].toDuration(value),
    fromByteSize: (size: ByteSize.ByteSize, target: DataUnit): number => ByteSize.toUnit(size, DATA_UNITS[target].unit),
    toByteSize: (value: number | bigint, from: DataUnit): Option.Option<ByteSize.ByteSize> => tryMakeByteSize(value, from).pipe(Option.orElse(() => (Predicate.isNumber(value) && Number.Number.isFinite(value) && value >= 0 ? ByteSize.fromString(`${value} ${DATA_UNITS[from].unit}`) : Option.none()))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Unit };
