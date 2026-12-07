import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Data, Equivalence, Function, Option, type Predicate } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly sensitivity?: Intl.CollatorOptions['sensitivity'];
    readonly outOfOrder?: number;
}> {
    // --- [INTL]

    static readonly #intl = Function.memoize(({ locales, sensitivity = 'base' }: Query) => ({
        collator: new Intl.Collator(locales, { usage: 'search', sensitivity, ignorePunctuation: true }),
        words: new Intl.Segmenter(locales, { granularity: 'word' }),
        graphemes: new Intl.Segmenter(locales, { granularity: 'grapheme' }),
        fuzzy: new UFuzzy({
            intraMode: 1,
            unicode: true,
            interSplit: String.raw`[^\p{L}\p{Nd}']+`,
            interBound: String.raw`[^\p{L}\p{Nd}]`,
            intraSplit: String.raw`\p{Ll}\p{Lu}`,
            intraBound: String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`,
            intraChars: String.raw`[\p{L}\p{Nd}']`,
            toLower: (text) => text.toLowerCase(),
            compare: new Intl.Collator(locales, { usage: 'sort', sensitivity, numeric: true }).compare,
        }),
    }));
    static readonly #fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gu, ''));
    static readonly default = new Query({});

    // --- [OPERATIONS]

    readonly equivalence = Equivalence.make<string>((left, right) => Query.#intl(this).collator.compare(left, right) === 0);
    readonly #words = (text: string): readonly string[] =>
        Iterator.from(Query.#intl(this).words.segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment)
            .toArray();
    readonly containsWords = (phrase: string): Predicate.Predicate<string> => {
        const wanted = this.#words(phrase);
        return (text) => Array.isReadonlyArrayNonEmpty(wanted) && (this.equivalence(text, phrase) || Array.containsWith(Equivalence.Array(this.equivalence))(Array.window(this.#words(text), wanted.length), wanted));
    };
    readonly index = <A>(candidates: readonly A[], names: (candidate: A) => readonly string[]) => {
        const { fuzzy, graphemes } = Query.#intl(this);
        const entries = candidates.flatMap((item, owner) => names(item).map((name) => ({ owner, item, name })));
        const haystack = entries.map(({ name }) => Query.#fold(name));
        const found = (query: string) => {
            const needle = Query.#fold(query).replaceAll(/(?<=^|\s)-+/gu, '');
            const search = (outOfOrder: number) => fuzzy.search(haystack, needle, outOfOrder, Number.POSITIVE_INFINITY);
            const permuted = search(this.outOfOrder ?? 3);
            const [filtered, info] = permuted;
            const [, ranked, sorted] = info === null && Array.isReadonlyArrayNonEmpty(filtered ?? []) ? search(0) : permuted;
            const hits = [...(ranked === null ? [] : sorted.map((position) => ({ ...Array.getUnsafe(entries, Array.getUnsafe(ranked.idx, position)), ranges: Array.getUnsafe(ranked.ranges, position) }))), ...(filtered ?? []).map((hit) => ({ ...Array.getUnsafe(entries, hit), ranges: Array.empty<number>() }))];
            return Map.groupBy(hits, ({ owner }) => owner)
                .values()
                .flatMap(Array.take(1))
                .toArray();
        };
        return {
            rank: (query: string): readonly A[] => (query.trim() === '' ? candidates : found(query).map(({ item }) => item)),
            matches: (query: string) =>
                found(query).map(({ item, name, ranges }) => {
                    const units = Iterator.from(graphemes.segment(name))
                        .flatMap((cluster) =>
                            Query.#fold(cluster.segment)
                                .split('')
                                .map(() => cluster),
                        )
                        .toArray();
                    const spans = Array.chunksOf(ranges, 2).flatMap(([from, to = 0]) =>
                        Array.get(units, from).pipe(
                            Option.zipWith(Array.get(units, to - 1), (first, last) => [first.index, last.index + last.segment.length] as const),
                            Option.toArray,
                        ),
                    );
                    return {
                        item,
                        name,
                        ranges: Array.reduce(spans, Array.empty<readonly [start: number, end: number]>(), (merged, [start, end]) =>
                            Array.matchRight(merged, {
                                onEmpty: () => [[start, end] as const],
                                onNonEmpty: (before, [first, last]) => (start <= last ? [...before, [first, end] as const] : [...merged, [start, end] as const]),
                            }),
                        ),
                    };
                }),
        };
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
