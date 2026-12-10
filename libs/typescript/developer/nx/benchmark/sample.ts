import { Array, Boolean, Effect, Equal, Function, Number, Random } from 'effect';
import { errorFunction, extentSorted, maxSorted, mean, medianAbsoluteDeviation, medianSorted, numericSort, quantile, quantileSorted, sampleWithReplacement, uniqueCountSorted, wilcoxonRankSum } from 'simple-statistics';

// --- [MODELS] --------------------------------------------------------------------------

class Sample {
    // --- [CONSTRUCTORS]

    readonly sorted: readonly number[];

    private constructor(sorted: readonly number[]) {
        this.sorted = sorted;
    }

    static readonly of = (values: readonly number[]): Sample => new Sample(numericSort(values.flatMap((value) => (globalThis.Number.isFinite(value) ? [value + 0] : []))));

    // --- [ROUND_COMPARISON]

    static readonly compareRounds = (baseline: readonly (readonly number[])[], candidate: readonly (readonly number[])[], options?: { readonly iterations?: number; readonly confidence?: number; readonly seed?: number }) => {
        const stats = Sample.of(baseline.flat()).compare(Sample.of(candidate.flat()));
        const replicates = roundDeltas(baseline, candidate, { ...options, probability: 0.5 });
        const { sorted, count } = replicates;
        const pValue = count === 0 ? 1 : Number.min(1, (2 * (1 + Number.min(sorted.filter((value) => value >= 0).length, sorted.filter((value) => value <= 0).length))) / (count + 1));
        return { ...stats, pValue, exact: false, ...confidenceBounds(replicates, options?.confidence) };
    };

    static readonly bootstrapQuantileDeltaCI = (baseline: readonly (readonly number[])[], candidate: readonly (readonly number[])[], options: { readonly probability: number; readonly iterations?: number; readonly confidence?: number; readonly seed?: number }) =>
        confidenceBounds(roundDeltas(baseline, candidate, options), options.confidence);

    // --- [DISTRIBUTION]

    get max(): number {
        return this.sorted.length === 0 ? 0 : maxSorted(this.sorted);
    }

    get median(): number {
        return this.sorted.length === 0 ? 0 : medianSorted(this.sorted);
    }

    get p90(): number {
        return this.quantile(0.9);
    }

    quantile(probability: number): number {
        return this.sorted.length === 0 ? 0 : quantileSorted(this.sorted, globalThis.Number.isNaN(probability) ? 0 : Number.clamp(probability, { minimum: 0, maximum: 1 }));
    }

    mean(): number {
        return this.sorted.length === 0 ? 0 : mean(this.sorted);
    }

    summary() {
        return Array.match(this.sorted, {
            onEmpty: () => ({ count: 0, min: 0, max: 0, mean: 0, median: 0, p90: 0, p95: 0, iqr: 0, mad: 0 }),
            onNonEmpty: (sorted) => {
                const [min, max] = extentSorted(sorted);
                return { count: sorted.length, min, max, mean: mean(sorted), median: medianSorted(sorted), p90: quantileSorted(sorted, 0.9), p95: quantileSorted(sorted, 0.95), iqr: quantileSorted(sorted, 0.75) - quantileSorted(sorted, 0.25), mad: medianAbsoluteDeviation(sorted) };
            },
        });
    }

    // --- [HYPOTHESIS_TESTING]

    compare(candidate: Sample) {
        return Boolean.match(Array.isReadonlyArrayNonEmpty(this.sorted) && Array.isReadonlyArrayNonEmpty(candidate.sorted), {
            onFalse: () => ({ u: 0, u1: 0, z: 0, pValue: 1, exact: false, baselineMedian: this.median, candidateMedian: candidate.median, hodgesLehmann: 0, deltaRatio: 0, shift: 0, cliffsDelta: 0 }),
            onTrue: () => {
                const [n1, n2] = [this.sorted.length, candidate.sorted.length];
                const total = n1 + n2;
                const u1 = wilcoxonRankSum(this.sorted, candidate.sorted) - (n1 * (n1 + 1)) / 2;
                const pooled = numericSort(Array.appendAll(this.sorted, candidate.sorted));
                const tieSum = Array.isReadonlyArrayNonEmpty(pooled) && uniqueCountSorted(pooled) < total ? Number.sumAll(Array.groupWith(pooled, Equal.equals).map(({ length }) => length ** 3 - length)) : 0;
                const [u, mu] = [Number.min(u1, n1 * n2 - u1), (n1 * n2) / 2];
                const sigma = Math.sqrt(Number.max(0, ((n1 * n2) / 12) * (total + 1 - tieSum / (total * (total - 1)))));
                const z = sigma > 0 ? Number.max(0, mu - u - 0.5) / sigma : 0;
                const exact = tieSum === 0 && n1 * n2 <= 400;
                const pValue = Boolean.match(exact, {
                    onTrue: () => {
                        const [limit, small, large] = [Math.round(u), Number.min(n1, n2), Number.max(n1, n2)];
                        const steps = Array.makeBy(small, Number.increment);
                        const poly = Array.reduce(
                            steps,
                            Array.makeBy(limit + 1, (k): number => (k === 0 ? 1 : 0)),
                            (acc, i) => {
                                const num = acc.map((c, k) => c - (k >= large + i ? (acc[k - large - i] ?? 0) : 0));
                                return Array.makeBy(limit + 1, (k) => Number.sumAll(Array.makeBy(Math.floor(k / i) + 1, (m) => num[k - m * i] ?? 0)));
                            },
                        );
                        const ways = Array.reduce(steps, 1, (acc, step) => (acc * (total - step + 1)) / step);
                        return Number.clamp((2 * Number.sumAll(poly)) / ways, { minimum: 0, maximum: 1 });
                    },
                    onFalse: () => (sigma > 0 && z > 0 ? Number.clamp(1 - errorFunction(z / Math.SQRT2), { minimum: 0, maximum: 1 }) : 1),
                });
                const [baselineMedian, candidateMedian] = [this.median, candidate.median];
                const [hlLeft, hlRight] = n1 * n2 <= 10_000 ? ([this.sorted, candidate.sorted] as const) : ([Array.makeBy(100, (i) => this.quantile((i + 0.5) / 100)), Array.makeBy(100, (i) => candidate.quantile((i + 0.5) / 100))] as const);
                return {
                    u,
                    u1,
                    z,
                    pValue,
                    exact,
                    baselineMedian,
                    candidateMedian,
                    hodgesLehmann: medianSorted(numericSort(hlLeft.flatMap((b) => hlRight.map((c) => c - b)))) + 0,
                    deltaRatio: baselineMedian === 0 ? Math.sign(candidateMedian) : (candidateMedian - baselineMedian) / Math.abs(baselineMedian),
                    shift: mu === u1 ? 0 : Math.sign(mu - u1),
                    cliffsDelta: Number.clamp(1 - (2 * u1) / (n1 * n2), { minimum: -1, maximum: 1 }),
                };
            },
        });
    }

    bootstrapCI(options?: { readonly iterations?: number; readonly confidence?: number; readonly seed?: number | string; readonly statistic?: (sample: Sample) => number }) {
        const [statistic, pool] = [options?.statistic ?? ((sample: Sample) => sample.median), [...this.sorted]];
        return resample(pool.length > 0, options, (next) => statistic(new Sample(numericSort(sampleWithReplacement(pool, pool.length, next))))).pipe(Effect.map((bounds) => ({ estimate: pool.length === 0 ? 0 : statistic(this), ...bounds })));
    }

    bootstrapDeltaCI(candidate: Sample, options?: { readonly iterations?: number; readonly confidence?: number; readonly seed?: number | string }) {
        const [basePool, candPool] = [[...this.sorted], [...candidate.sorted]];
        return resample(basePool.length > 0 && candPool.length > 0, options, (next) => medianSorted(numericSort(sampleWithReplacement(candPool, candPool.length, next))) - medianSorted(numericSort(sampleWithReplacement(basePool, basePool.length, next)))).pipe(
            Effect.map((bounds) => ({ medianDiff: basePool.length === 0 || candPool.length === 0 ? 0 : candidate.median - this.median, ...bounds })),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const randomIndex = (seed: number, length: number): number => {
    const mixed = Math.imul((seed ^ (seed >>> 16)) >>> 0, 0x7f_eb_35_2d);
    const final = Math.imul((mixed ^ (mixed >>> 15)) >>> 0, 0x84_6c_a6_8b);
    return Math.floor((((final ^ (final >>> 16)) >>> 0) / 4_294_967_296) * length);
};

const roundDeltas = (baseline: readonly (readonly number[])[], candidate: readonly (readonly number[])[], { probability, iterations = 1000, seed = 0x7a_31_29_ab }: { readonly probability: number; readonly iterations?: number; readonly seed?: number }) => {
    const pools = [baseline, candidate].map((rounds) =>
        rounds.flatMap((round) => {
            const finite = round.filter(globalThis.Number.isFinite);
            return Array.isReadonlyArrayNonEmpty(finite) ? [finite] : [];
        }),
    );
    const requested = globalThis.Number.isFinite(iterations) ? Number.max(1, Math.floor(iterations)) : 1000;
    const count = pools.every(Array.isReadonlyArrayNonEmpty) ? requested : 0;
    const draw = (rounds: readonly Array.NonEmptyReadonlyArray<number>[], offset: number): number =>
        quantile(
            Array.makeBy(rounds.length, (index) => {
                const round = Array.getUnsafe(rounds, randomIndex(offset + index, rounds.length));
                const roundSeed = Math.imul(offset + index, 0x9e_37_79_b9);
                return Array.makeBy(round.length, (sample) => Array.getUnsafe(round, randomIndex(roundSeed + sample, round.length)));
            }).flat(),
            probability,
        );
    const sorted = numericSort(
        Array.makeBy(count, (index) => {
            const offset = Math.imul(seed + index, 0x85_eb_ca_6b);
            const [left, right] = pools;
            return draw(right ?? [], offset) - draw(left ?? [], offset ^ 0xc2_b2_ae_35);
        }),
    );
    return { sorted, count };
};

const confidenceBounds = ({ sorted, count }: ReturnType<typeof roundDeltas>, confidence = 0.95) => {
    const level = globalThis.Number.isFinite(confidence) ? Number.clamp(confidence, { minimum: 0, maximum: 1 }) : 0.95;
    const tail = (1 - level) / 2;
    return { lower: count > 0 ? quantileSorted(sorted, tail) : 0, upper: count > 0 ? quantileSorted(sorted, 1 - tail) : 0, confidence: level, iterations: count };
};

const resample = (active: boolean, options: { readonly iterations?: number; readonly confidence?: number; readonly seed?: number | string } | undefined, draw: (next: () => number) => number) => {
    const rawIterations = options?.iterations ?? 1000;
    const iterations = globalThis.Number.isFinite(rawIterations) ? Number.max(1, Math.floor(rawIterations)) : 1000;
    const rawConfidence = options?.confidence ?? 0.95;
    const confidence = globalThis.Number.isFinite(rawConfidence) ? Number.clamp(rawConfidence, { minimum: 0, maximum: 1 }) : 0.95;
    const tail = (1 - confidence) / 2;
    return Effect.gen(function* () {
        const rng = yield* Random.Random;
        const replicates = active ? numericSort(Array.makeBy(iterations, () => draw(() => rng.nextDoubleUnsafe()))) : [];
        return { lower: active ? quantileSorted(replicates, tail) : 0, upper: active ? quantileSorted(replicates, 1 - tail) : 0, confidence, iterations };
    }).pipe(options?.seed === undefined ? Function.identity : Random.withSeed(options.seed));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sample };
