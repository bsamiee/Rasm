import { Array, Equal, Function, Number, Option } from 'effect';
import { errorFunction, extentSorted, maxSorted, mean, medianAbsoluteDeviation, medianSorted, numericSort, quantile, quantileSorted, uniqueCountSorted, wilcoxonRankSum } from 'simple-statistics';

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
        const baselineMedian = this.median;
        const candidateMedian = candidate.median;
        return Option.match(Option.all([Option.liftPredicate(this.sorted, Array.isReadonlyArrayNonEmpty), Option.liftPredicate(candidate.sorted, Array.isReadonlyArrayNonEmpty)]), {
            onNone: () => ({ u: 0, u1: 0, z: 0, pValue: 1, exact: false, baselineMedian, candidateMedian, deltaRatio: 0, shift: 0 }),
            onSome: ([baseline, measured]) => {
                const n1 = baseline.length;
                const n2 = measured.length;
                const total = n1 + n2;
                const u1 = wilcoxonRankSum(baseline, measured) - (n1 * (n1 + 1)) / 2;
                const pooled = Array.sort(Array.appendAll(baseline, measured), Number.Order);
                const tieSum = uniqueCountSorted(pooled) < total ? Number.sumAll(Array.groupWith(pooled, Equal.equals).map(({ length }) => length ** 3 - length)) : 0;
                const u = Number.min(u1, n1 * n2 - u1);
                const mu = (n1 * n2) / 2;
                const sigma = Math.sqrt(Number.max(0, ((n1 * n2) / 12) * (total + 1 - tieSum / (total * (total - 1)))));
                const z = sigma > 0 ? Number.max(0, mu - u - 0.5) / sigma : 0;
                const exact = tieSum === 0 && n1 * n2 <= 400;
                const pValue = exact
                    ? Function.pipe(Math.round(u), (limit) => {
                          const large = Number.max(n1, n2);
                          const { counts, ways } = Array.reduce(Array.makeBy(Number.min(n1, n2), Number.increment), { counts: Array.makeBy(limit + 1, (k): number => (k === 0 ? 1 : 0)), ways: 1 }, (state, i) => {
                              const numerator = state.counts.map((c, k) => c - (state.counts[k - large - i] ?? 0));
                              return {
                                  counts: Array.makeBy(limit + 1, (k) => Number.sumAll(Array.makeBy(Math.floor(k / i) + 1, (m) => numerator[k - m * i] ?? 0))),
                                  ways: (state.ways * (total - i + 1)) / i,
                              };
                          });
                          return Number.clamp((2 * Number.sumAll(counts)) / ways, { minimum: 0, maximum: 1 });
                      })
                    : Number.clamp(sigma > 0 && z > 0 ? 1 - errorFunction(z / Math.SQRT2) : 1, { minimum: 0, maximum: 1 });
                return { u, u1, z, pValue, exact, baselineMedian, candidateMedian, deltaRatio: baselineMedian === 0 ? Math.sign(candidateMedian) : (candidateMedian - baselineMedian) / Math.abs(baselineMedian), shift: mu === u1 ? 0 : Math.sign(mu - u1) };
            },
        });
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sample };
