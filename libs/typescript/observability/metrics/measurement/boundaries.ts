import { Array, Formatter, Number, Option, Result, Schema } from 'effect';
import { MetricsError } from '#/errors';
import { Unit } from '#/measurement/unit';

// --- [TYPES] ---------------------------------------------------------------------------

type ConvertibleUnit = typeof Unit.Time.Type | typeof Unit.Data.Type | typeof Unit.Frequency.Type | typeof Unit.Ratio.Type;
type LinearOptions = { readonly min: number; readonly max: number; readonly count: number; readonly precision?: undefined } | { readonly min: number; readonly max: number; readonly precision: number; readonly count?: undefined };
type LogarithmicOptions = { readonly min: number; readonly max: number; readonly count: number; readonly precision?: undefined } | { readonly min: number; readonly max: number; readonly precision: number; readonly count?: undefined };
type ExponentialOptions =
    | { readonly min: number; readonly max: number; readonly scale: number; readonly maxProjectedBuckets?: number | undefined; readonly maxBuckets?: undefined; readonly maxScale?: undefined; readonly precision?: undefined }
    | { readonly min: number; readonly max: number; readonly maxBuckets: number; readonly maxScale?: number | undefined; readonly maxProjectedBuckets?: number | undefined; readonly scale?: undefined; readonly precision?: undefined }
    | { readonly min: number; readonly max: number; readonly precision: number; readonly maxProjectedBuckets?: number | undefined; readonly scale?: undefined; readonly maxBuckets?: undefined; readonly maxScale?: undefined };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIN_SCALE = -10;
const MAX_SCALE = 20;
const DEFAULT_MAX_PROJECTED_BUCKETS = 1024;
const EXPONENT_MASK = 0x7f_f0_00_00;
const SIGNIFICAND_MASK = 0x00_0f_ff_ff;
const EXPONENT_BIAS = 1023;
const MIN_NORMAL_EXPONENT = -1022;
const MAX_NORMAL_EXPONENT = 1023;
const MIN_NORMAL = 2 ** MIN_NORMAL_EXPONENT;
const FLOAT_VIEW = new DataView(new ArrayBuffer(8));

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const RelativePrecision = Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThan(1));
const BucketCount = Schema.Int.check(Schema.isGreaterThanOrEqualTo(2));
const Scale = Schema.Int.check(Schema.isBetween({ minimum: MIN_SCALE, maximum: MAX_SCALE }));
const MaxBuckets = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

class Boundaries extends Schema.Class<Boundaries, { readonly brand: unique symbol }>('Boundaries')({ values: Schema.NonEmptyArray(Schema.Finite).check(Schema.makeFilter((values) => Array.window(values, 2).every(([below, above]) => below < above), { expected: 'strictly ascending finite boundaries' })) }) {
    static readonly Spec = Schema.TaggedUnion({
        Linear: { min: Schema.Finite, max: Schema.Finite, count: Schema.optionalKey(BucketCount), precision: Schema.optionalKey(Positive) },
        Logarithmic: { min: Positive, max: Positive, count: Schema.optionalKey(BucketCount), precision: Schema.optionalKey(RelativePrecision) },
        Exponential: { min: Positive, max: Positive, scale: Schema.optionalKey(Scale), maxBuckets: Schema.optionalKey(MaxBuckets), maxScale: Schema.optionalKey(Scale), maxProjectedBuckets: Schema.optionalKey(MaxBuckets), precision: Schema.optionalKey(RelativePrecision) },
    }).check(
        Schema.makeFilter(
            (spec) =>
                spec.min < spec.max &&
                (spec._tag === 'Exponential'
                    ? [spec.scale, spec.maxBuckets, spec.precision].filter((value) => value !== undefined).length === 1 && (spec.maxScale === undefined || spec.maxBuckets !== undefined)
                    : (spec.count !== undefined) !== (spec.precision !== undefined)),
            { expected: 'valid histogram boundary specification' },
        ),
    );
    static readonly linear = (options: LinearOptions): Boundaries => Result.getOrThrow(linearResult(options));
    static readonly logarithmic = (options: LogarithmicOptions): Boundaries => Result.getOrThrow(logarithmicResult(options));
    static readonly exponential = (options: ExponentialOptions): Boundaries => Result.getOrThrow(exponentialResult(options));
    static readonly decode = (input: unknown): Result.Result<Boundaries, MetricsError> => decodeSpec(input).pipe(Result.mapError((error) => MetricsError.of({ _tag: 'InvalidBoundaries' }, Formatter.format(input), error)), Result.flatMap(fromSpec));

    rescale(from: typeof Unit.Time.Type, to: typeof Unit.Time.Type): Boundaries;
    rescale(from: typeof Unit.Data.Type, to: typeof Unit.Data.Type): Boundaries;
    rescale(from: typeof Unit.Frequency.Type, to: typeof Unit.Frequency.Type): Boundaries;
    rescale(from: typeof Unit.Ratio.Type, to: typeof Unit.Ratio.Type): Boundaries;
    rescale(from: ConvertibleUnit, to: ConvertibleUnit): Boundaries {
        return Result.getOrThrow(
            decodeBoundaries(
                (isTime(from) && isTime(to) ? Array.map(this.values, (value) => Unit.convert(value, from, to)) : undefined) ??
                    (isData(from) && isData(to) ? Array.map(this.values, (value) => Unit.convert(value, from, to)) : undefined) ??
                    (isFrequency(from) && isFrequency(to) ? Array.map(this.values, (value) => Unit.convert(value, from, to)) : undefined) ??
                    (isRatio(from) && isRatio(to) ? Array.map(this.values, (value) => Unit.convert(value, from, to)) : undefined) ??
                    Array.map(this.values, () => Number.Number.NaN),
                `${from}->${to}`,
            ),
        );
    }

    merge(other: Boundaries): Boundaries {
        const deduped = Array.dedupeAdjacent(Array.sort([...this.values, ...other.values], Number.Order));
        return Boundaries.make({ values: Array.isReadonlyArrayNonEmpty(deduped) ? deduped : this.values });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeValues = Schema.decodeUnknownResult(Boundaries);
const decodeSpec = Schema.decodeUnknownResult(Boundaries.Spec);
const isTime = Schema.is(Unit.Time);
const isData = Schema.is(Unit.Data);
const isFrequency = Schema.is(Unit.Frequency);
const isRatio = Schema.is(Unit.Ratio);

const decodeBoundaries = (values: readonly number[], subject: string): Result.Result<Boundaries, MetricsError> => decodeValues({ values }).pipe(Result.mapError((error) => MetricsError.of({ _tag: 'InvalidBoundaries' }, subject, error)));

const floatBits = (value: number): { readonly hi: number; readonly lo: number } => {
    FLOAT_VIEW.setFloat64(0, value);
    return { hi: FLOAT_VIEW.getUint32(0), lo: FLOAT_VIEW.getUint32(4) };
};

const normalBase2 = (value: number): number => ((floatBits(value).hi & EXPONENT_MASK) >> 20) - EXPONENT_BIAS;

const isPowerOfTwo = (value: number): boolean => {
    const { hi, lo } = floatBits(value);
    return (hi & SIGNIFICAND_MASK) === 0 && lo === 0;
};

const minNormalIndex = (scale: number): number => MIN_NORMAL_EXPONENT << scale;
const maxNormalIndex = (scale: number): number => ((MAX_NORMAL_EXPONENT + 1) << scale) - 1;
const normalizeZero = (scale: number): number => (scale === 0 ? 0 : scale);

const exponentialIndex = (value: number, scale: number): number => {
    const shift = -scale;
    const subnormalOffset = shift < 2 ? 1 : 0;
    return (
        (scale <= 0 && value < MIN_NORMAL ? (MIN_NORMAL_EXPONENT >> shift) - subnormalOffset : undefined) ??
        (scale <= 0 && isPowerOfTwo(value) ? (normalBase2(value) - 1) >> shift : undefined) ??
        (scale <= 0 ? normalBase2(value) >> shift : undefined) ??
        (value <= MIN_NORMAL ? minNormalIndex(scale) - 1 : undefined) ??
        (isPowerOfTwo(value) ? (normalBase2(value) << scale) - 1 : undefined) ??
        Number.min(maxNormalIndex(scale), Math.floor(Math.log(value) * (Math.LOG2E * 2 ** scale)))
    );
};

const linearResult = (options: LinearOptions): Result.Result<Boundaries, MetricsError> => {
    const valid = Number.Number.isFinite(options.min) && Number.Number.isFinite(options.max) && options.min < options.max && (options.count !== undefined) !== (options.precision !== undefined);
    const precisionCount = options.precision !== undefined && Number.Number.isFinite(options.precision) && options.precision > 0 ? Number.max(1, Math.ceil((options.max - options.min) / (2 * options.precision))) + 1 : Number.Number.NaN;
    const count = options.count ?? precisionCount;
    const step = (options.max - options.min) / (count - 1);
    return valid && Number.Number.isSafeInteger(count) && count >= 2
        ? decodeBoundaries(
              Array.makeBy(count, (index) => (index === 0 ? options.min : undefined) ?? (index === count - 1 ? options.max : undefined) ?? options.min + index * step),
              'linear',
          )
        : Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'linear'));
};

const logarithmicResult = (options: LogarithmicOptions): Result.Result<Boundaries, MetricsError> => {
    const valid = Number.Number.isFinite(options.min) && Number.Number.isFinite(options.max) && options.min > 0 && options.min < options.max && (options.count !== undefined) !== (options.precision !== undefined);
    const precisionCount = options.precision !== undefined && Number.Number.isFinite(options.precision) && options.precision > 0 && options.precision < 1 ? Number.max(1, Math.ceil((Math.log(options.max) - Math.log(options.min)) / Math.log((1 + options.precision) / (1 - options.precision)))) + 1 : Number.Number.NaN;
    const count = options.count ?? precisionCount;
    const ratio = (options.max / options.min) ** (1 / (count - 1));
    return valid && Number.Number.isSafeInteger(count) && count >= 2
        ? decodeBoundaries(
              Array.makeBy(count, (index) => (index === 0 ? options.min : undefined) ?? (index === count - 1 ? options.max : undefined) ?? options.min * ratio ** index),
              'logarithmic',
          )
        : Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'logarithmic'));
};

const exponentialResult = (options: ExponentialOptions): Result.Result<Boundaries, MetricsError> => {
    const maxProjectedBuckets = options.maxProjectedBuckets ?? DEFAULT_MAX_PROJECTED_BUCKETS;
    const validRange =
        Number.Number.isFinite(options.min) &&
        Number.Number.isFinite(options.max) &&
        options.min > 0 &&
        options.min < options.max &&
        Number.Number.isSafeInteger(maxProjectedBuckets) &&
        maxProjectedBuckets >= 1 &&
        [options.scale, options.maxBuckets, options.precision].filter((value) => value !== undefined).length === 1 &&
        (options.maxScale === undefined || options.maxBuckets !== undefined);
    const scaleResult: Result.Result<number, MetricsError> =
        (validRange && options.scale !== undefined
            ? Result.liftPredicate(
                  options.scale,
                  (scale) => Number.Number.isSafeInteger(scale) && Number.between(scale, { minimum: MIN_SCALE, maximum: MAX_SCALE }),
                  () => MetricsError.of({ _tag: 'InvalidBoundaries' }, 'exponential scale'),
              ).pipe(Result.map(normalizeZero))
            : undefined) ??
        (validRange && options.maxBuckets !== undefined
            ? Result.liftPredicate(
                  options.maxBuckets,
                  (maxBuckets) => Number.Number.isSafeInteger(maxBuckets) && maxBuckets >= 1 && (options.maxScale === undefined || (Number.Number.isSafeInteger(options.maxScale) && Number.between(options.maxScale, { minimum: MIN_SCALE, maximum: MAX_SCALE }))),
                  () => MetricsError.of({ _tag: 'InvalidBoundaries' }, 'exponential maxBuckets'),
              ).pipe(
                  Result.flatMap((maxBuckets) => {
                      const upper = options.maxScale ?? MAX_SCALE;
                      const raw = Number.clamp(Math.floor(Math.log2(maxBuckets / (Math.log2(options.max) - Math.log2(options.min)))), { minimum: MIN_SCALE, maximum: upper });
                      const fits = (scale: number): boolean => exponentialIndex(options.max, scale) - exponentialIndex(options.min, scale) + 1 <= maxBuckets;
                      const rawFits = fits(raw);
                      const chosen =
                          (rawFits && raw < upper && fits(raw + 1) ? Option.some(normalizeZero(raw + 1)) : undefined) ??
                          (rawFits ? Option.some(normalizeZero(raw)) : undefined) ??
                          (raw > MIN_SCALE
                              ? Array.findFirst(
                                    Array.makeBy(raw - MIN_SCALE, (offset) => raw - 1 - offset),
                                    fits,
                                ).pipe(Option.map(normalizeZero))
                              : Option.none<number>());
                      return Result.fromOption(chosen, () => MetricsError.of({ _tag: 'InvalidBoundaries' }, 'unsatisfiable maxBuckets'));
                  }),
              )
            : undefined) ??
        (validRange && options.precision !== undefined
            ? Result.liftPredicate(
                  options.precision,
                  (precision) => Number.Number.isFinite(precision) && precision > 0 && precision < 1,
                  () => MetricsError.of({ _tag: 'InvalidBoundaries' }, 'exponential precision'),
              ).pipe(Result.map((precision) => normalizeZero(Number.clamp(Math.ceil(Math.log2(Math.LN2 / (2 * Math.atanh(precision)))), { minimum: MIN_SCALE, maximum: MAX_SCALE }))))
            : undefined) ??
        Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'exponential'));
    return Result.flatMap(scaleResult, (scale) => {
        const start = exponentialIndex(options.min, scale);
        const end = exponentialIndex(options.max, scale);
        const bucketCount = end - start + 1;
        const maxIdx = scale <= 0 ? MAX_NORMAL_EXPONENT >> -scale : maxNormalIndex(scale);
        const upperEdge = Number.min(end + 1, maxIdx);
        const projectedCount = upperEdge - start + 1;
        const inv = Math.LN2 * 2 ** -scale;
        const minIdx = minNormalIndex(scale);
        return (options.maxBuckets !== undefined && bucketCount > options.maxBuckets) || projectedCount > maxProjectedBuckets || projectedCount < 1
            ? Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'exponential'))
            : decodeBoundaries(
                  Array.makeBy(projectedCount, (offset) => {
                      const index = start + offset;
                      return (
                          (scale <= 0 ? 2 ** (index << -scale) : undefined) ??
                          (index === maxIdx ? 2 * Math.exp((index - (1 << scale)) * inv) : undefined) ??
                          (index === minIdx ? MIN_NORMAL : undefined) ??
                          (index === minIdx - 1 ? Math.exp((index + (1 << scale)) * inv) / 2 : undefined) ??
                          Math.exp(index * inv)
                      );
                  }),
                  'exponential',
              );
    });
};

const fromSpec = Boundaries.Spec.match({
    Linear: ({ min, max, count, precision }) => (count !== undefined ? linearResult({ min, max, count }) : undefined) ?? (precision !== undefined ? linearResult({ min, max, precision }) : undefined) ?? Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'linear')),
    Logarithmic: ({ min, max, count, precision }) => (count !== undefined ? logarithmicResult({ min, max, count }) : undefined) ?? (precision !== undefined ? logarithmicResult({ min, max, precision }) : undefined) ?? Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'logarithmic')),
    Exponential: ({ min, max, scale, maxBuckets, maxScale, maxProjectedBuckets, precision }) =>
        (scale !== undefined ? exponentialResult({ min, max, scale, maxProjectedBuckets }) : undefined) ??
        (maxBuckets !== undefined ? exponentialResult({ min, max, maxBuckets, maxScale, maxProjectedBuckets }) : undefined) ??
        (precision !== undefined ? exponentialResult({ min, max, precision, maxProjectedBuckets }) : undefined) ??
        Result.fail(MetricsError.of({ _tag: 'InvalidBoundaries' }, 'exponential')),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Boundaries };
