import { Array, Boolean, Number, Option, Order, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_BOOTSTRAP_ITERATIONS = 1000;
const DEFAULT_CONFIDENCE = 0.95;
const DEFAULT_SEED = 0x5eedcafe;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISTRIBUTION]

const quantile = (values: Array.NonEmptyReadonlyArray<number>, probability: number): number => {
    const sorted = Array.sort(values, Order.Number);
    const index = Number.clamp(probability, { minimum: 0, maximum: 1 }) * (sorted.length - 1);
    const low = Math.floor(index);
    const high = Math.ceil(index);
    const lower = sorted[low] ?? sorted[0];
    const upper = sorted[high] ?? sorted[0];
    return lower + (upper - lower) * (index - low);
};

const median = (values: Array.NonEmptyReadonlyArray<number>): number => quantile(values, 0.5);

const p90 = (values: Array.NonEmptyReadonlyArray<number>): number => quantile(values, 0.9);

const p95 = (values: Array.NonEmptyReadonlyArray<number>): number => quantile(values, 0.95);

const mad = (values: Array.NonEmptyReadonlyArray<number>): number => {
    const center = median(values);
    return median(Array.map(values, (value) => Math.abs(value - center)));
};

const summary = (values: Array.NonEmptyReadonlyArray<number>) => ({
    count: values.length,
    min: Array.min(values, Order.Number),
    max: Array.max(values, Order.Number),
    mean: Number.sumAll(values) / values.length,
    median: median(values),
    p90: p90(values),
    p95: p95(values),
    mad: mad(values),
});

// --- [HYPOTHESIS_TESTING]

const rankSamples = (baseline: Array.NonEmptyReadonlyArray<number>, candidate: Array.NonEmptyReadonlyArray<number>) => {
    const tagged = [...baseline.map((value) => ({ group: 'baseline' as const, value })), ...candidate.map((value) => ({ group: 'candidate' as const, value }))];
    const groups = Array.groupWith(Array.sortWith(tagged, Struct.get('value'), Order.Number), (left, right) => left.value === right.value);
    const [, ranked] = Array.mapAccum(groups, 0, (offset, group) => {
        const count = group.length;
        const midrank = offset + (count + 1) / 2;
        const baselineCount = group.filter(({ group: kind }) => kind === 'baseline').length;
        return [offset + count, { baselineRank: midrank * baselineCount, tieTerm: count ** 3 - count }] as const;
    });
    const n1 = baseline.length;
    const n2 = candidate.length;
    const u1 = Number.sumAll(ranked.map(Struct.get('baselineRank'))) - (n1 * (n1 + 1)) / 2;
    const tieSum = Number.sumAll(ranked.map(Struct.get('tieTerm')));
    return { n1, n2, u1, tieSum };
};

const cliffsDelta = (baseline: Array.NonEmptyReadonlyArray<number>, candidate: Array.NonEmptyReadonlyArray<number>): number => {
    const { n1, n2, u1 } = rankSamples(baseline, candidate);
    return Number.clamp(1 - (2 * u1) / (n1 * n2), { minimum: -1, maximum: 1 });
};

const mannWhitneyU = (baseline: Array.NonEmptyReadonlyArray<number>, candidate: Array.NonEmptyReadonlyArray<number>) => {
    const { n1, n2, u1, tieSum } = rankSamples(baseline, candidate);
    const total = n1 + n2;
    const u = Number.min(u1, n1 * n2 - u1);
    const mu = (n1 * n2) / 2;
    const variance = Number.max(0, ((n1 * n2) / 12) * (total + 1 - tieSum / (total * (total - 1))));
    const positiveSigma = Option.liftPredicate(Math.sqrt(variance), Number.isGreaterThan(0));
    const z = positiveSigma.pipe(
        Option.map((sd) => Number.max(0, Math.abs(u - mu) - 0.5) / sd),
        Option.getOrElse(() => 0),
    );
    const exact = tieSum === 0 && n1 * n2 <= 400;
    const pValue = Boolean.match(exact, {
        onTrue: () => {
            const limit = Math.floor(u);
            const baseRow: readonly number[] = Array.makeBy(limit + 1, (k) => (k === 0 ? 1 : 0));
            const initialRows: readonly (readonly number[])[] = Array.replicate(baseRow, n2 + 1);
            const finalRows = Array.reduce(Array.makeBy(n1, Number.increment), initialRows, (prev) => Array.scan(Array.makeBy(n2, Number.increment), baseRow, (left, j) => Array.makeBy(limit + 1, (k) => (left[k] ?? 0) + (k >= j ? (prev[j]?.[k - j] ?? 0) : 0))));
            const ways = Array.reduce(Array.makeBy(Number.min(n1, n2), Number.increment), 1, (acc, step) => (acc * (total - step + 1)) / step);
            return Number.clamp((2 * Number.sumAll(finalRows[n2] ?? baseRow)) / ways, { minimum: 0, maximum: 1 });
        },
        onFalse: () =>
            positiveSigma.pipe(
                Option.map(() => {
                    const x = z / Math.SQRT2;
                    const t = 1 / (1 + 0.3275911 * x);
                    return Number.clamp(t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429)))) * Math.exp(-(x * x)), { minimum: 0, maximum: 1 });
                }),
                Option.getOrElse(() => 1),
            ),
    });
    const baselineMedian = median(baseline);
    const candidateMedian = median(candidate);
    const deltaRatio = baselineMedian === 0 ? Math.sign(candidateMedian) : (candidateMedian - baselineMedian) / Math.abs(baselineMedian);
    const shift = Math.sign(mu - u1);
    const delta = Number.clamp(1 - (2 * u1) / (n1 * n2), { minimum: -1, maximum: 1 });
    return { u, u1, z, pValue, exact, baselineMedian, candidateMedian, deltaRatio, shift, cliffsDelta: delta };
};

const benjaminiHochberg = (pValues: readonly number[]): readonly number[] =>
    Array.match(pValues, {
        onEmpty: () => [],
        onNonEmpty: (items) => {
            const count = items.length;
            const ordered = items.map((pValue, index) => ({ pValue: Number.clamp(pValue, { minimum: 0, maximum: 1 }), index })).toSorted(Order.mapInput(Order.Number, Struct.get('pValue')));
            const [, adjusted] = Array.mapAccum(Array.reverse(ordered), 1, (runningMin, entry, reverseIndex) => {
                const rank = count - reverseIndex;
                const qValue = Number.clamp(Number.min(runningMin, (entry.pValue * count) / rank), { minimum: 0, maximum: 1 });
                return [qValue, { index: entry.index, qValue }] as const;
            });
            return adjusted.toSorted(Order.mapInput(Order.Number, Struct.get('index'))).map(Struct.get('qValue'));
        },
    });

// --- [BOOTSTRAP_AND_REGRESSION]

const resample = (values: Array.NonEmptyReadonlyArray<number>, seed: number, offset: number): Array.NonEmptyReadonlyArray<number> =>
    Array.makeBy(values.length, (slot) => {
        const mixed = (Math.imul(seed, 0x9e3779b1) + Math.imul(offset + slot + 1, 0x85ebca6b)) >>> 0;
        const state = (mixed + 0x9e3779b9) >>> 0;
        const step = Math.imul(state ^ (state >>> 15), 1 | state);
        const mixedStep = (step + Math.imul(step ^ (step >>> 7), 61 | step)) ^ step;
        const unit = ((mixedStep ^ (mixedStep >>> 14)) >>> 0) / 0x100000000;
        return values[Math.floor(unit * values.length)] ?? values[0];
    });

const bootstrapCI = (
    values: Array.NonEmptyReadonlyArray<number>,
    options?: {
        readonly iterations?: number;
        readonly confidence?: number;
        readonly seed?: number;
        readonly statistic?: (sample: Array.NonEmptyReadonlyArray<number>) => number;
    },
) => {
    const iterations = Number.max(1, Math.floor(options?.iterations ?? DEFAULT_BOOTSTRAP_ITERATIONS));
    const confidence = Number.clamp(options?.confidence ?? DEFAULT_CONFIDENCE, { minimum: 0, maximum: 1 });
    const seed = options?.seed ?? DEFAULT_SEED;
    const statistic = options?.statistic ?? median;
    const tail = (1 - confidence) / 2;
    const replicates = Array.makeBy(iterations, (iteration) => statistic(resample(values, seed, iteration * values.length)));
    return {
        estimate: statistic(values),
        lower: quantile(replicates, tail),
        upper: quantile(replicates, 1 - tail),
        confidence,
        iterations,
    };
};

const bootstrapDeltaCI = ({
    baseline,
    candidate,
    iterations = DEFAULT_BOOTSTRAP_ITERATIONS,
    confidence = DEFAULT_CONFIDENCE,
    seed = DEFAULT_SEED,
}: {
    readonly baseline: Array.NonEmptyReadonlyArray<number>;
    readonly candidate: Array.NonEmptyReadonlyArray<number>;
    readonly iterations?: number;
    readonly confidence?: number;
    readonly seed?: number;
}) => {
    const count = Number.max(1, Math.floor(iterations));
    const clamped = Number.clamp(confidence, { minimum: 0, maximum: 1 });
    const tail = (1 - clamped) / 2;
    const stride = baseline.length + candidate.length;
    const diffs = Array.makeBy(count, (iteration) => {
        const baseSample = resample(baseline, seed, iteration * stride);
        const candSample = resample(candidate, seed ^ 0x27d4eb2d, iteration * stride + baseline.length);
        return median(candSample) - median(baseSample);
    });
    return {
        medianDiff: median(candidate) - median(baseline),
        lower: quantile(diffs, tail),
        upper: quantile(diffs, 1 - tail),
        confidence: clamped,
        iterations: count,
    };
};

const ordinaryLeastSquares = (points: readonly (readonly [x: number, y: number])[]) =>
    Array.match(points, {
        onEmpty: () => ({ slope: 0, intercept: 0, rSquared: 0 }),
        onNonEmpty: (items) => {
            const count = items.length;
            const meanX = Number.sumAll(items.map(([x]) => x)) / count;
            const meanY = Number.sumAll(items.map(([, y]) => y)) / count;
            const ssXX = Number.sumAll(items.map(([x]) => (x - meanX) ** 2));
            const ssXY = Number.sumAll(items.map(([x, y]) => (x - meanX) * (y - meanY)));
            const ssYY = Number.sumAll(items.map(([, y]) => (y - meanY) ** 2));
            const slope = Number.divide(ssXY, ssXX).pipe(Option.getOrElse(() => 0));
            const intercept = meanY - slope * meanX;
            const rSquared = Boolean.match(ssXX === 0, {
                onTrue: () => 0,
                onFalse: () =>
                    Number.divide(ssXY * ssXY, ssXX * ssYY).pipe(
                        Option.map((value) => Number.clamp(value, { minimum: 0, maximum: 1 })),
                        Option.getOrElse(() => 1),
                    ),
            });
            return { slope, intercept, rSquared };
        },
    });

const leakSlope = (series: readonly number[]) => ordinaryLeastSquares(series.map((y, index) => [index, y] as const));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Stats = {
    quantile,
    median,
    p90,
    p95,
    mad,
    summary,
    cliffsDelta,
    mannWhitneyU,
    benjaminiHochberg,
    bootstrapCI,
    bootstrapDeltaCI,
    ordinaryLeastSquares,
    leakSlope,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stats };
