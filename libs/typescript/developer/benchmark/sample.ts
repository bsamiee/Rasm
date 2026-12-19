import { Array, Equal, Function, Iterable, Number, Option, pipe } from 'effect';
import { errorFunction, extentSorted, mean, medianAbsoluteDeviation, medianSorted, numericSort, probit, quantileSorted, wilcoxonRankSum } from 'simple-statistics';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXACT_SIGNED_RANK_MAX = 50;
const EXACT_MANN_WHITNEY_MAX_PAIRS = 400;
const DIRECT_RATIO_MAX_PAIRS = 1024;
const BISECTION_STEPS = 64;

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalTail = (z: number): number => Number.clamp(1 - errorFunction(z / Math.SQRT2), { minimum: 0, maximum: 1 });
const positive = (values: readonly number[]): values is Array.NonEmptyReadonlyArray<number> => Array.isReadonlyArrayNonEmpty(values) && values[0] > 0;
const finite = (values: readonly number[]) =>
    values
        .values()
        .filter((value) => globalThis.Number.isFinite(value))
        .map((value) => value + 0)
        .toArray();

const doubledRanks = (sorted: readonly number[], key: (value: number) => number = Function.identity): readonly number[] =>
    Array.match(sorted, {
        onEmpty: () => [],
        onNonEmpty: (values) =>
            Array.mapAccum(
                Array.groupWith(values, (left, right) => key(left) === key(right)),
                0,
                (offset, { length }) => [offset + length, Array.replicate(2 * offset + length + 1, length)],
            )[1].flat(),
    });

const subsetSums = (ranks: readonly number[], maximum = Infinity): readonly number[] => ranks.reduce<readonly number[]>((counts, rank) => Array.makeBy(Number.min(counts.length + rank, maximum + 1), (sum) => (counts[sum] ?? 0) + (counts[sum - rank] ?? 0)), [1]);

const rankSums = (ranks: readonly number[], size: number): readonly number[] =>
    ranks.reduce<readonly (readonly number[])[]>(
        (state, rank) => state.map((kept, chosen) => Array.match(state[chosen - 1] ?? [], { onEmpty: () => kept, onNonEmpty: (used) => Array.makeBy(Number.max(kept.length, used.length + rank), (sum) => (kept[sum] ?? 0) + (used[sum - rank] ?? 0)) })),
        Array.makeBy(size + 1, (chosen) => (chosen === 0 ? [1] : [])),
    )[size] ?? [];

const criticalRank = (pairs: number, sigma: number, counts: Option.Option<readonly number[]>, alpha: number): number =>
    Option.match(counts, {
        onSome: (exact) => {
            const tail = (alpha * Number.sumAll(exact)) / 2;
            return Number.max(0, Iterable.size(Iterable.takeWhile(Iterable.scan(exact, 0, Number.sum), (ways) => ways <= tail)) - 2);
        },
        onNone: () => Number.clamp(Math.floor(pairs / 2 - 0.5 - sigma * probit(1 - alpha / 2)), { minimum: 0, maximum: Math.floor((pairs - 1) / 2) }),
    });

const upperBound = (sorted: readonly number[], target: number, low = 0, high = sorted.length): number => {
    const mid = low + Math.floor((high - low) / 2);
    return low >= high ? low : upperBound(sorted, target, ...((sorted[mid] ?? Infinity) <= target ? ([mid + 1, high] as const) : ([low, mid] as const)));
};

// --- [MODELS] --------------------------------------------------------------------------

class Sample {
    readonly sorted: readonly number[];
    private constructor(sorted: readonly number[]) {
        this.sorted = sorted;
    }

    static readonly of = (values: readonly number[]): Sample => new Sample(numericSort(finite(values)));
    static readonly roundsFloor = (base: number, candidate: number): number => {
        const size = Number.min(base, candidate);
        return size > 0 ? Number.min(1, 2 / Array.makeBy(size, Number.increment).reduce((ways, index) => (ways * (base + candidate - index + 1)) / index, 1)) : 1;
    };
    static readonly signedRank = (differences: readonly number[], alpha: number) => {
        const clean = finite(differences);
        const changed = clean.filter((delta) => delta !== 0);
        const ordered = changed.toSorted((left, right) => Math.abs(left) - Math.abs(right));
        const ranks = doubledRanks(ordered, Math.abs);
        const weight = Number.sumAll(ranks);
        const above = Number.sumAll(Array.zipWith(ranks, ordered, (rank, delta) => (delta > 0 ? rank : 0)));
        const tail = Number.min(above, weight - above);
        const pValue = ranks.length <= EXACT_SIGNED_RANK_MAX ? Number.min(1, (2 * Number.sumAll(subsetSums(ranks, tail))) / 2 ** ranks.length) : normalTail(Number.max(0, Math.abs(2 * above - weight) - 2) / Math.sqrt(Number.sumAll(ranks.values().map((rank) => rank ** 2))));
        const walsh = numericSort(clean.flatMap((left, index) => clean.slice(index).map((right) => (left + right) / 2)));
        const n = clean.length;
        const count = walsh.length;
        const critical = criticalRank(count, Math.sqrt((n * (n + 1) * (2 * n + 1)) / 24), n <= EXACT_SIGNED_RANK_MAX ? Option.some(subsetSums(Array.makeBy(n, Number.increment).slice(0, n))) : Option.none(), alpha);
        return { shift: count === 0 ? 0 : medianSorted(walsh), pValue, resolution: Number.min(1, 2 ** (1 - (changed.length === 0 ? n : changed.length))), lower: walsh[critical] ?? 0, upper: walsh[count - critical - 1] ?? 0 };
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

    ratioTo(candidate: Sample, alpha: number) {
        return Option.all([Option.liftPredicate(this.sorted, positive), Option.liftPredicate(candidate.sorted, positive)]).pipe(
            Option.filter(([baseline, measured]) => Sample.roundsFloor(baseline.length, measured.length) < alpha && alpha < 1),
            Option.map(([baseline, measured]) => {
                const size = Number.min(baseline.length, measured.length);
                const ranks = baseline.length + measured.length;
                const total = baseline.length * measured.length;
                const critical = criticalRank(total, Math.sqrt((total * (ranks + 1)) / 12), total <= EXACT_MANN_WHITNEY_MAX_PAIRS ? Option.some(rankSums(Array.makeBy(ranks, Number.increment), size).slice((size * (size + 1)) / 2)) : Option.none(), alpha);
                const orderAt =
                    total <= DIRECT_RATIO_MAX_PAIRS
                        ? pipe(numericSort(baseline.flatMap((x) => measured.map((y) => y / x))), (ratios) => (index: number) => ratios[index] ?? 0)
                        : (index: number) =>
                              Math.exp(
                                  Array.makeBy(BISECTION_STEPS, Function.identity).reduce<readonly [low: number, high: number]>(
                                      ([low, high]) => {
                                          const mid = (low + high) / 2;
                                          const threshold = Math.exp(mid);
                                          return Number.sumAll(baseline.map((x) => upperBound(measured, threshold * x))) > index ? [low, mid] : [mid, high];
                                      },
                                      [Math.log(Array.headNonEmpty(measured) / Array.lastNonEmpty(baseline)), Math.log(Array.lastNonEmpty(measured) / Array.headNonEmpty(baseline))],
                                  )[1],
                              );
                return { ratio: total % 2 === 1 ? orderAt((total - 1) / 2) : Math.sqrt(orderAt(total / 2 - 1) * orderAt(total / 2)), lower: orderAt(critical), upper: orderAt(total - 1 - critical) };
            }),
        );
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
                const exact = sigma > 0 && n1 * n2 <= EXACT_MANN_WHITNEY_MAX_PAIRS;
                const pValue = exact
                    ? pipe(doubledRanks(pooled), (ranks) => {
                          const size = Number.min(n1, n2);
                          const distance = 2 * Math.abs(u1 - mu);
                          const center = size * (ranks.length + 1);
                          const counts = rankSums(ranks, size);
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
