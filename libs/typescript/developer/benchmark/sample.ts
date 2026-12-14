import { Array, Equal, Number, Option, pipe } from 'effect';
import { errorFunction, extentSorted, mean, medianAbsoluteDeviation, medianSorted, numericSort, probit, quantileSorted, wilcoxonRankSum } from 'simple-statistics';

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalTail = (z: number): number => Number.clamp(1 - errorFunction(z / Math.SQRT2), { minimum: 0, maximum: 1 });
const doubledRanks = (sorted: readonly number[], key: (value: number) => number = (value) => value): readonly number[] =>
    Array.match(sorted, {
        onEmpty: () => [],
        onNonEmpty: (values) =>
            Array.mapAccum(
                Array.groupWith(values, (l, r) => key(l) === key(r)),
                0,
                (offset, { length }) => [offset + length, Array.replicate(2 * offset + length + 1, length)],
            )[1].flat(),
    });
const subsetSums = (ranks: readonly number[], limit: number): readonly number[] => ranks.reduce<readonly number[]>((counts, rank) => Array.makeBy(Number.min(limit + 1, counts.length + rank), (sum) => (counts[sum] ?? 0) + (counts[sum - rank] ?? 0)), [1]);

// --- [MODELS] --------------------------------------------------------------------------

class Sample {
    readonly sorted: readonly number[];
    private constructor(sorted: readonly number[]) {
        this.sorted = sorted;
    }

    static readonly of = (values: readonly number[]): Sample => new Sample(numericSort(values.flatMap((v) => (globalThis.Number.isFinite(v) ? [v + 0] : []))));
    static readonly pairsFloor = (pairs: number): number => Number.min(1, 2 ** (1 - pairs));
    static readonly roundsFloor = (base: number, candidate: number): number => {
        const size = Number.min(base, candidate);
        return size > 0 ? Number.min(1, 2 / Array.makeBy(size, Number.increment).reduce((ways, i) => (ways * (base + candidate - i + 1)) / i, 1)) : 1;
    };
    static readonly signedRank = (differences: readonly number[], alpha: number) => {
        const changed = differences.filter((d) => d !== 0);
        const ordered = changed.toSorted((l, r) => Math.abs(l) - Math.abs(r));
        const ranks = doubledRanks(ordered, Math.abs);
        const weight = Number.sumAll(ranks);
        const positive = Number.sumAll(Array.zipWith(ranks, ordered, (rank, delta) => (delta > 0 ? rank : 0)));
        const tail = Number.min(positive, weight - positive);
        const sigma = Math.sqrt(Number.sumAll(ranks.map((rank) => rank ** 2)));
        const pValue = ranks.length <= 50 ? Number.min(1, (2 * Number.sumAll(subsetSums(ranks, tail))) / 2 ** ranks.length) : normalTail(Math.abs(2 * positive - weight) / sigma);
        const walsh = numericSort(differences.flatMap((l, i) => differences.slice(i).map((r) => (l + r) / 2)));
        const n = differences.length;
        const count = walsh.length;
        const critical =
            n <= 50
                ? subsetSums(Array.makeBy(n, Number.increment), Math.floor(count / 2)).reduce(({ cumulative, rank }, ways, k) => ({ cumulative: cumulative + ways, rank: cumulative + ways <= (alpha * 2 ** n) / 2 ? k + 1 : rank }), { cumulative: 0, rank: 0 }).rank
                : Math.round(Number.max(0, count / 2 - Math.sqrt((n * (n + 1) * (2 * n + 1)) / 24) * probit(1 - alpha / 2)));
        return { shift: count === 0 ? 0 : medianSorted(walsh), pValue, resolution: Sample.pairsFloor(changed.length === 0 ? n : changed.length), lower: walsh[critical] ?? 0, upper: walsh[count - critical - 1] ?? 0 };
    };

    get median(): number {
        return this.sorted.length === 0 ? 0 : medianSorted(this.sorted);
    }
    get p90(): number {
        return this.quantile(0.9);
    }
    quantile(probability: number): number {
        return this.sorted.length === 0 ? 0 : quantileSorted(this.sorted, globalThis.Number.isNaN(probability) ? 0 : Number.clamp(probability, { minimum: 0, maximum: 1 }));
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
                const tieSum = Number.sumAll(Array.groupWith(pooled, Equal.equals).map(({ length }) => length ** 3 - length));
                const u = Number.min(u1, n1 * n2 - u1);
                const mu = (n1 * n2) / 2;
                const sigma = Math.sqrt(Number.max(0, ((n1 * n2) / 12) * (total + 1 - tieSum / (total * (total - 1)))));
                const z = sigma > 0 ? Number.max(0, mu - u - 0.5) / sigma : 0;
                const exact = sigma > 0 && n1 * n2 <= 400;
                const pValue = exact
                    ? pipe(doubledRanks(pooled), (ranks) => {
                          const size = Number.min(n1, n2);
                          const distance = 2 * Math.abs(u1 - mu);
                          const center = size * (ranks.length + 1);
                          const counts =
                              ranks.reduce<readonly (readonly number[])[]>(
                                  (state, rank) => state.map((kept, chosen) => Array.match(state[chosen - 1] ?? [], { onEmpty: () => kept, onNonEmpty: (used) => Array.makeBy(Number.max(kept.length, used.length + rank), (sum) => (kept[sum] ?? 0) + (used[sum - rank] ?? 0)) })),
                                  Array.makeBy(size + 1, (chosen) => (chosen === 0 ? [1] : [])),
                              )[size] ?? [];
                          return Number.sumAll(counts.filter((_, sum) => Math.abs(sum - center) >= distance)) / Number.sumAll(counts);
                      })
                    : normalTail(z);
                return { u, u1, z, pValue, exact, baselineMedian, candidateMedian, deltaRatio: baselineMedian === 0 ? Math.sign(candidateMedian) : (candidateMedian - baselineMedian) / Math.abs(baselineMedian), shift: mu === u1 ? 0 : Math.sign(mu - u1) };
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sample };
