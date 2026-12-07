import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Data, Equivalence, Function, Option, Order, type Predicate } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly sensitivity?: Intl.CollatorOptions['sensitivity'];
    readonly outOfOrder?: number;
}> {
    // --- [INTL]

    static readonly #collator = Function.memoize((self: Query) => new Intl.Collator(self.locales, { usage: 'search', sensitivity: self.sensitivity ?? 'base', ignorePunctuation: true }));
    static readonly #sortCollator = Function.memoize((self: Query) => new Intl.Collator(self.locales, { usage: 'sort', sensitivity: self.sensitivity ?? 'base', numeric: true }));
    static readonly #segmenter = Function.memoize((self: Query) => new Intl.Segmenter(self.locales, { granularity: 'word' }));
    static readonly #fuzzy = Function.memoize(
        (self: Query) =>
            new UFuzzy({
                intraMode: 1,
                unicode: true,
                interSplit: String.raw`[^\p{L}\p{Nd}']+`,
                interBound: String.raw`[^\p{L}\p{Nd}]`,
                intraSplit: String.raw`\p{Ll}\p{Lu}`,
                intraBound: String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`,
                intraChars: String.raw`[\p{L}\p{Nd}']`,
                toLower: (text) => text.toLowerCase(),
                toUpper: (text) => text.toUpperCase(),
                compare: self.order,
            }),
    );

    // --- [DEFAULTS]

    static readonly default = new Query({});
    static readonly fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gu, ''));

    // --- [OPERATIONS]

    readonly equivalence: Equivalence.Equivalence<string> = Equivalence.make((left, right) => Query.#collator(this).compare(left, right) === 0);
    readonly order: Order.Order<string> = Order.make((left, right) => Order.Number(Query.#sortCollator(this).compare(left, right), 0));
    readonly words = (text: string): readonly string[] =>
        Iterator.from(Query.#segmenter(this).segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment)
            .toArray();
    readonly containsWords = (phrase: string): Predicate.Predicate<string> => {
        const wanted = this.words(phrase);
        const holds = Array.containsWith(Equivalence.Array(this.equivalence))(wanted);
        return (text) => Array.isReadonlyArrayNonEmpty(wanted) && (this.equivalence(text, phrase) || holds(Array.window(this.words(text), wanted.length)));
    };
    readonly index = <A>(candidates: readonly A[], names: (candidate: A) => readonly string[]) => {
        const entries = candidates.flatMap((item, owner) => names(item).map((name) => ({ owner, item, name })));
        const haystack = entries.map(({ name }) => Query.fold(name));
        const found = (query: string) => {
            const needle = Query.fold(query).replaceAll(/(?<=^|\s)-+/gu, '');
            const search = (outOfOrder: number) => Query.#fuzzy(this).search(haystack, needle, outOfOrder, Number.POSITIVE_INFINITY);
            const permuted = search(this.outOfOrder ?? 3);
            const [filtered, info] = permuted;
            const [kept, ranked, sorted] = info === null && Array.isReadonlyArrayNonEmpty(filtered ?? []) ? search(0) : permuted;
            const placed = new Set(kept);
            const hits = [
                ...(ranked === null ? [] : sorted.map((position) => ({ ...Array.getUnsafe(entries, Array.getUnsafe(ranked.idx, position)), ranges: Array.getUnsafe(ranked.ranges, position) }))),
                ...(filtered ?? []).filter((hit) => !placed.has(hit)).map((hit) => ({ ...Array.getUnsafe(entries, hit), ranges: Array.empty<number>() })),
            ];
            return Map.groupBy(hits, ({ owner }) => owner)
                .values()
                .flatMap(Array.take(1))
                .toArray();
        };
        return {
            rank: (query: string): readonly A[] => (query.trim() === '' ? candidates : found(query).map(({ item }) => item)),
            matches: (query: string) =>
                found(query).map(({ item, name, ranges }) => {
                    const units = name
                        .matchAll(/\P{M}\p{M}*/gu)
                        .flatMap((cluster) => Array.replicate([cluster.index, cluster.index + cluster[0].length] as const, Query.fold(cluster[0]).length))
                        .toArray();
                    const spans = Array.chunksOf(ranges, 2).flatMap(([from, to = 0]) =>
                        Array.get(units, from).pipe(
                            Option.zipWith(Array.get(units, to - 1), ([start], [, end]) => [start, end] as const),
                            Option.toArray,
                        ),
                    );
                    return {
                        item,
                        name,
                        ranges: Array.reduce(spans, Array.empty<readonly [start: number, end: number]>(), (merged, [start, end]) =>
                            Array.matchRight(merged, {
                                onEmpty: () => [[start, end] as const],
                                onNonEmpty: (before, [first, last]) => (start <= last ? [...before, [first, Math.max(last, end)] as const] : [...merged, [start, end] as const]),
                            }),
                        ),
                    };
                }),
        } as const;
    };
    readonly rank = <A>(query: string, candidates: readonly A[], names: (candidate: A) => readonly string[]): readonly A[] => (query.trim() === '' ? candidates : this.index(candidates, names).rank(query));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
