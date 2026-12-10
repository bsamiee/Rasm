import { Array, Boolean, Effect, Function, Match, Number, Order, Random, Schema, Struct } from 'effect';
import { errorFunction, linearRegression, linearRegressionLine, mean, medianSorted, numericSort, quantileSorted, rSquared, sampleWithReplacement } from 'simple-statistics';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BOOTSTRAP_DEFAULTS = { iterations: 1000, confidence: 0.95 } as const;
const HL_GRID_POINTS = 100;
const MIN_KENDALL_TAU = 0.5;

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampUnit = (value: number, fallback: number): number => (globalThis.Number.isFinite(value) ? Number.clamp(value, { minimum: 0, maximum: 1 }) : fallback);

const bootstrapParams = (options?: { readonly iterations?: number; readonly confidence?: number }) => {
    const rawIterations = options?.iterations ?? BOOTSTRAP_DEFAULTS.iterations;
    const iterations = globalThis.Number.isFinite(rawIterations) ? Number.max(1, Math.floor(rawIterations)) : BOOTSTRAP_DEFAULTS.iterations;
    const confidence = clampUnit(options?.confidence ?? BOOTSTRAP_DEFAULTS.confidence, BOOTSTRAP_DEFAULTS.confidence);
    return { iterations, confidence, tail: (1 - confidence) / 2 };
};

// --- [MODELS] --------------------------------------------------------------------------

class Sample extends Schema.Class<Sample, { readonly brand: unique symbol }>('Sample')({
    sorted: Schema.Array(Schema.Finite),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (values: readonly number[]): Sample => new Sample({ sorted: numericSort(values.filter(globalThis.Number.isFinite)) });

    // --- [STATISTICS]

    static readonly adjustFdr = (pValues: readonly number[]): readonly number[] =>
        Array.match(pValues, {
            onEmpty: () => [],
            onNonEmpty: (items) => {
                const count = items.length;
                const ordered = items.map((pValue, index) => ({ pValue: clampUnit(pValue, 1), index })).toSorted(Order.mapInput(Order.Number, Struct.get('pValue')));
                const [, adjusted] = Array.mapAccum(Array.reverse(ordered), 1, (runningMin, entry, reverseIndex) => {
                    const qValue = Number.clamp(Number.min(runningMin, (entry.pValue * count) / (count - reverseIndex)), { minimum: 0, maximum: 1 });
                    return [qValue, { index: entry.index, qValue }] as const;
                });
                return adjusted.toSorted(Order.mapInput(Order.Number, Struct.get('index'))).map(Struct.get('qValue'));
            },
        });

    static readonly trend = (series: readonly number[]) => {
        const points = series.flatMap((y, index) => (globalThis.Number.isFinite(y) ? [[index, y]] : []));
        if (points.length < 2) {
            return { slope: 0, intercept: points[0]?.[1] ?? 0, rSquared: 0, theilSenSlope: 0 };
        }
        const fit = linearRegression(points);
        const finiteSlope = globalThis.Number.isFinite(fit.m);
        const slope = finiteSlope ? fit.m : 0;
        const intercept = globalThis.Number.isFinite(fit.b) ? fit.b : mean(points.map(([, y = 0]) => y));
        const rawR2 = finiteSlope ? rSquared(points, linearRegressionLine(fit)) : 0;
        const coeff = Match.value({ finiteSlope, finiteR2: globalThis.Number.isFinite(rawR2) }).pipe(
            Match.when({ finiteR2: true }, () => Number.clamp(rawR2, { minimum: 0, maximum: 1 })),
            Match.when({ finiteSlope: true }, () => 1),
            Match.orElse(() => 0),
        );
        const slopes = points.flatMap(([xi = 0, yi = 0], i) => points.slice(i + 1).flatMap(([xj = 0, yj = 0]) => (xj === xi ? [] : [(yj - yi) / (xj - xi)])));
        return { slope, intercept, rSquared: coeff, theilSenSlope: Array.isReadonlyArrayNonEmpty(slopes) ? medianSorted(numericSort(slopes)) : 0 };
    };

    static readonly kendallTau = (pairs: readonly (readonly [proxy: number, canonical: number])[], options?: { readonly minDeltaProxy?: number; readonly minDeltaCanonical?: number; readonly threshold?: number }) => {
        const minProxy = globalThis.Number.isFinite(options?.minDeltaProxy ?? 0) ? Number.max(0, options?.minDeltaProxy ?? 0) : 0;
        const minCanonical = globalThis.Number.isFinite(options?.minDeltaCanonical ?? 0) ? Number.max(0, options?.minDeltaCanonical ?? 0) : 0;
        const threshold = globalThis.Number.isFinite(options?.threshold ?? MIN_KENDALL_TAU) ? Number.clamp(options?.threshold ?? MIN_KENDALL_TAU, { minimum: -1, maximum: 1 }) : MIN_KENDALL_TAU;
        const finite = pairs.filter(([px, cx]) => globalThis.Number.isFinite(px) && globalThis.Number.isFinite(cx));
        const comparisons = finite.flatMap(([px, cx], i) =>
            finite.slice(i + 1).flatMap(([py, cy]) => {
                const [dx, dy] = [px - py, cx - cy];
                const [tiedX, tiedY] = [Math.abs(dx) < minProxy, Math.abs(dy) < minCanonical];
                return tiedX && tiedY ? [] : [{ sx: tiedX ? 0 : Math.sign(dx), sy: tiedY ? 0 : Math.sign(dy) }];
            }),
        );
        const evaluated = comparisons.length;
        const concordant = comparisons.filter(({ sx, sy }) => sx * sy > 0).length;
        const discordant = comparisons.filter(({ sx, sy }) => sx * sy < 0).length;
        const tiesProxy = comparisons.filter(({ sx }) => sx === 0).length;
        const tiesCanonical = comparisons.filter(({ sy }) => sy === 0).length;
        const denom = Math.sqrt((evaluated - tiesProxy) * (evaluated - tiesCanonical));
        const tau = denom > 0 ? Number.clamp((concordant - discordant) / denom, { minimum: -1, maximum: 1 }) : 0;
        return { tau, concordant, discordant, tiesProxy, tiesCanonical, pairs: evaluated, valid: evaluated > 0 && tau >= threshold };
    };

    // --- [DISTRIBUTION]

    get count(): number {
        return this.sorted.length;
    }

    get min(): number {
        return this.sorted[0] ?? 0;
    }

    get max(): number {
        return this.sorted.at(-1) ?? 0;
    }

    get median(): number {
        return this.quantile(0.5);
    }

    get p90(): number {
        return this.quantile(0.9);
    }

    get p95(): number {
        return this.quantile(0.95);
    }

    get iqr(): number {
        return this.quantile(0.75) - this.quantile(0.25);
    }

    quantile(probability: number): number {
        return this.sorted.length === 0 ? 0 : quantileSorted(this.sorted, globalThis.Number.isNaN(probability) ? 0 : Number.clamp(probability, { minimum: 0, maximum: 1 }));
    }

    mean(): number {
        return this.sorted.length === 0 ? 0 : mean(this.sorted);
    }

    mad(): number {
        return this.sorted.length === 0 ? 0 : medianSorted(numericSort(this.sorted.map((value) => Math.abs(value - this.median))));
    }

    summary() {
        return { count: this.count, min: this.min, max: this.max, mean: this.mean(), median: this.median, p90: this.p90, p95: this.p95, iqr: this.iqr, mad: this.mad() };
    }

    // --- [HYPOTHESIS_TESTING]

    compare(candidate: Sample) {
        if (!Array.isReadonlyArrayNonEmpty(this.sorted) || !Array.isReadonlyArrayNonEmpty(candidate.sorted)) {
            return { u: 0, u1: 0, z: 0, pValue: 1, exact: false, baselineMedian: this.median, candidateMedian: candidate.median, hodgesLehmann: 0, deltaRatio: 0, shift: 0, cliffsDelta: 0 };
        }
        const tagged = Array.sortWith(
            Array.appendAll(
                Array.map(this.sorted, (value) => ({ baseline: true, value })),
                Array.map(candidate.sorted, (value) => ({ baseline: false, value })),
            ),
            Struct.get('value'),
            Order.Number,
        );
        const [, ranked] = Array.mapAccum(
            Array.groupWith(tagged, (left, right) => left.value === right.value),
            0,
            (offset, group) => {
                const count = group.length;
                const baseCount = group.filter(({ baseline }) => baseline).length;
                return [offset + count, { baseRank: (offset + (count + 1) / 2) * baseCount, tieTerm: count ** 3 - count }] as const;
            },
        );
        const [n1, n2] = [this.sorted.length, candidate.sorted.length];
        const total = n1 + n2;
        const u1 = Number.sumAll(ranked.map(Struct.get('baseRank'))) - (n1 * (n1 + 1)) / 2;
        const tieSum = Number.sumAll(ranked.map(Struct.get('tieTerm')));
        const u = Number.min(u1, n1 * n2 - u1);
        const mu = (n1 * n2) / 2;
        const sigma = Math.sqrt(Number.max(0, ((n1 * n2) / 12) * (total + 1 - tieSum / (total * (total - 1)))));
        const z = sigma > 0 ? Number.max(0, Math.abs(u - mu) - 0.5) / sigma : 0;
        const exact = tieSum === 0 && n1 * n2 <= 400;
        const pValue = Boolean.match(exact, {
            onTrue: () => {
                const limit = Math.round(u);
                const baseRow = Array.makeBy(limit + 1, (k): number => (k === 0 ? 1 : 0));
                const finalRows = Array.reduce(Array.makeBy(n1, Number.increment), Array.replicate(baseRow, n2 + 1), (prev) =>
                    Array.scan(Array.makeBy(n2, Number.increment), baseRow, (left, j) => Array.makeBy(limit + 1, (k) => (left[k] ?? 0) + (k >= j ? (prev[j]?.[k - j] ?? 0) : 0))),
                );
                const ways = Array.reduce(Array.makeBy(Number.min(n1, n2), Number.increment), 1, (acc, step) => (acc * (total - step + 1)) / step);
                return Number.clamp((2 * Number.sumAll(finalRows[n2] ?? baseRow)) / ways, { minimum: 0, maximum: 1 });
            },
            onFalse: () => (sigma > 0 && z > 0 ? Number.clamp(1 - errorFunction(z / Math.SQRT2), { minimum: 0, maximum: 1 }) : 1),
        });
        const [baselineMedian, candidateMedian] = [this.median, candidate.median];
        const deltaRatio = Match.value({ baselineMedian, candidateMedian }).pipe(
            Match.when({ baselineMedian: 0, candidateMedian: 0 }, () => 0),
            Match.when({ baselineMedian: 0 }, () => Math.sign(candidateMedian)),
            Match.when(
                ({ baselineMedian: base, candidateMedian: cand }) => base === cand,
                () => 0,
            ),
            Match.orElse(() => (candidateMedian - baselineMedian) / Math.abs(baselineMedian)),
        );
        const [hlLeft, hlRight] =
            n1 * n2 <= 10_000
                ? [this.sorted, candidate.sorted]
                : [Array.makeBy(HL_GRID_POINTS, (i) => this.quantile((i + 0.5) / HL_GRID_POINTS)), Array.makeBy(HL_GRID_POINTS, (i) => candidate.quantile((i + 0.5) / HL_GRID_POINTS))];
        return {
            u,
            u1,
            z,
            pValue,
            exact,
            baselineMedian,
            candidateMedian,
            hodgesLehmann: medianSorted(numericSort(hlLeft.flatMap((b) => hlRight.map((c) => c - b)))),
            deltaRatio,
            shift: mu === u1 ? 0 : Math.sign(mu - u1),
            cliffsDelta: Number.clamp(1 - (2 * u1) / (n1 * n2), { minimum: -1, maximum: 1 }),
        };
    }

    bootstrapCI(options?: { readonly iterations?: number; readonly confidence?: number; readonly seed?: number | string; readonly statistic?: (sample: Sample) => number }) {
        const { iterations, confidence, tail } = bootstrapParams(options);
        const statistic = options?.statistic ?? ((sample: Sample) => sample.median);
        return Effect.gen({ self: this }, function* () {
            if (this.sorted.length === 0) {
                return { estimate: 0, lower: 0, upper: 0, confidence, iterations };
            }
            const rng = yield* Random.Random;
            const pool = [...this.sorted];
            const replicates = numericSort(Array.makeBy(iterations, () => statistic(new Sample({ sorted: numericSort(sampleWithReplacement(pool, pool.length, () => rng.nextDoubleUnsafe())) }))));
            return { estimate: statistic(this), lower: quantileSorted(replicates, tail), upper: quantileSorted(replicates, 1 - tail), confidence, iterations };
        }).pipe(options?.seed === undefined ? Function.identity : Random.withSeed(options.seed));
    }

    bootstrapDeltaCI(candidate: Sample, options?: { readonly iterations?: number; readonly confidence?: number; readonly seed?: number | string }) {
        const { iterations, confidence, tail } = bootstrapParams(options);
        return Effect.gen({ self: this }, function* () {
            if (this.sorted.length === 0 || candidate.sorted.length === 0) {
                return { medianDiff: 0, lower: 0, upper: 0, confidence, iterations };
            }
            const rng = yield* Random.Random;
            const next = () => rng.nextDoubleUnsafe();
            const [basePool, candPool] = [[...this.sorted], [...candidate.sorted]];
            const diffs = numericSort(Array.makeBy(iterations, () => medianSorted(numericSort(sampleWithReplacement(candPool, candPool.length, next))) - medianSorted(numericSort(sampleWithReplacement(basePool, basePool.length, next)))));
            return { medianDiff: candidate.median - this.median, lower: quantileSorted(diffs, tail), upper: quantileSorted(diffs, 1 - tail), confidence, iterations };
        }).pipe(options?.seed === undefined ? Function.identity : Random.withSeed(options.seed));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sample };
