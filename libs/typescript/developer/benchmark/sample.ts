import { Array, Equal, Function, Iterable, Number, Option } from 'effect';
import { errorFunction, extentSorted, mean, medianAbsoluteDeviation, medianSorted, numericSort, probit, quantileSorted, wilcoxonRankSum } from 'simple-statistics';

// --- [VALUES] --------------------------------------------------------------------------

const EXACT_ADDITIONS = 2 ** 22;

// --- [TYPES] ---------------------------------------------------------------------------

class Sample {
    readonly sorted: readonly number[];
    private constructor(sorted: readonly number[]) {
        this.sorted = sorted;
    }

    static readonly of = (values: readonly number[]): Sample => new Sample(numericSort(keepFinite(values)));
    static readonly resolution = (base: number, head?: number): number => Number.min(1, head === undefined ? 2 ** (1 - base) : naturals(Number.min(base, head)).reduce((chance, index) => (chance * index) / (Number.max(base, head) + index), 2));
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

    signedRank(alpha: number) {
        const size = this.sorted.length;
        const exact = size ** 3 <= EXACT_ADDITIONS;
        const changed = this.sorted.filter((delta) => delta !== 0).toSorted((left, right) => Math.abs(left) - Math.abs(right));
        const ranks = doubledRanks(changed, Math.abs);
        const weight = Number.sumAll(ranks);
        const above = Number.sumAll(Array.zipWith(ranks, changed, (rank, delta) => (delta > 0 ? rank : 0)));
        const deviation = Math.sqrt(Number.sumAll(ranks.map((rank) => rank ** 2)));
        const averages = numericSort(this.sorted.flatMap((left, index) => this.sorted.slice(index).map((right) => (left + right) / 2)));
        const cut = cutoff(averages.length, Math.sqrt((size * (size + 1) * (2 * size + 1)) / 24), alpha, exact ? signedSums(naturals(size)) : undefined);
        return {
            shift: averages.length === 0 ? 0 : medianSorted(averages),
            lower: averages[cut] ?? 0,
            upper: averages[averages.length - 1 - cut] ?? 0,
            pValue: exact ? Number.min(1, 2 * Number.sumAll(signedSums(ranks, Number.min(above, weight - above)))) : normalTail((Math.abs(2 * above - weight) - 2) / deviation),
            resolution: Sample.resolution(changed.length === 0 ? size : changed.length),
        };
    }

    ratioTo(head: Sample, alpha: number) {
        return Option.all([Option.liftPredicate(this.sorted, isPositive), Option.liftPredicate(head.sorted, isPositive)]).pipe(
            Option.filter(([base, latest]) => Sample.resolution(base.length, latest.length) < alpha && alpha < 1),
            Option.map(([base, latest]) => {
                const total = base.length + latest.length;
                const size = Number.min(base.length, latest.length);
                const ratios = numericSort(base.flatMap((value) => latest.map((observed) => observed / value)));
                const cut = cutoff(ratios.length, Math.sqrt((ratios.length * (total + 1)) / 12), alpha, isExact(total, size) ? rankSums(naturals(total), size).slice((size * (size + 1)) / 2) : undefined);
                const ratioAt = (index: number) => ratios[index] ?? 0;
                return { ratio: Math.sqrt(ratioAt(Math.floor((ratios.length - 1) / 2)) * ratioAt(Math.floor(ratios.length / 2))), lower: ratioAt(cut), upper: ratioAt(ratios.length - 1 - cut) };
            }),
        );
    }

    rankSum(head: Sample) {
        const resolution = Sample.resolution(this.sorted.length, head.sorted.length);
        return Option.match(Option.all([Option.liftPredicate(this.sorted, Array.isReadonlyArrayNonEmpty), Option.liftPredicate(head.sorted, Array.isReadonlyArrayNonEmpty)]), {
            onNone: () => ({ u: 0, u1: 0, z: 0, pValue: 1, resolution, exact: false, shift: 0 }),
            onSome: ([base, latest]) => {
                const total = base.length + latest.length;
                const pairs = base.length * latest.length;
                const size = Number.min(base.length, latest.length);
                const u1 = wilcoxonRankSum(base, latest) - (base.length * (base.length + 1)) / 2;
                const distance = Math.abs(u1 - pairs / 2);
                const pooled = Array.sort(Array.appendAll(base, latest), Number.Order);
                const ties = Number.sumAll(Array.groupWith(pooled, Equal.equals).map(({ length }) => length ** 3 - length));
                const sigma = Math.sqrt(Number.max(0, (pairs / 12) * (total + 1 - ties / (total * (total - 1)))));
                const z = sigma > 0 ? Number.max(0, distance - 0.5) / sigma : 0;
                const exact = sigma > 0 && isExact(total, size);
                const counts = exact ? rankSums(doubledRanks(pooled), size) : [];
                const extreme = counts.filter((_, sum) => Math.abs(sum - size * (total + 1)) >= 2 * distance);
                return { u: pairs / 2 - distance, u1, z, pValue: exact ? Number.sumAll(extreme) / Number.sumAll(counts) : normalTail(z), resolution, exact, shift: Math.sign(pairs / 2 - u1) };
            },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const naturals = (count: number): readonly number[] => globalThis.Array.from({ length: count }, (_, index) => index + 1);
const isExact = (total: number, size: number): boolean => 2 * (total * size) ** 2 <= EXACT_ADDITIONS;
const normalTail = (z: number): number => Number.clamp(1 - errorFunction(Number.max(0, z) / Math.SQRT2), { minimum: 0, maximum: 1 });
const isPositive = (values: readonly number[]): values is Array.NonEmptyReadonlyArray<number> => Array.isReadonlyArrayNonEmpty(values) && values[0] > 0;
const keepFinite = (values: readonly number[]) =>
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

const signedSums = (ranks: readonly number[], maximum = Infinity): readonly number[] => ranks.reduce<readonly number[]>((chances, rank) => Array.makeBy(Number.min(chances.length + rank, maximum + 1), (sum) => ((chances[sum] ?? 0) + (chances[sum - rank] ?? 0)) / 2), [1]);

const rankSums = (ranks: readonly number[], size: number): readonly number[] =>
    ranks.reduce<readonly (readonly number[])[]>(
        (state, rank) => state.map((counts, index) => Array.match(state[index - 1] ?? [], { onEmpty: () => counts, onNonEmpty: (used) => Array.makeBy(Number.max(counts.length, used.length + rank), (sum) => (counts[sum] ?? 0) + (used[sum - rank] ?? 0)) })),
        Array.makeBy(size + 1, (index) => (index === 0 ? [1] : [])),
    )[size] ?? [];

const cutoff = (count: number, sigma: number, alpha: number, sums: readonly number[] | undefined): number => {
    const tail = (alpha / 2) * Number.sumAll(sums ?? []);
    const middle = (count - 1) / 2;
    return sums === undefined ? Number.clamp(Math.floor(middle - sigma * probit(1 - alpha / 2)), { minimum: 0, maximum: Math.floor(middle) }) : Number.max(0, Iterable.size(Iterable.takeWhile(Iterable.scan(sums, 0, Number.sum), (reached) => reached <= tail)) - 2);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sample };
