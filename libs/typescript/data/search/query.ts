import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Data, Equivalence, Function, HashSet, Option, Order, Predicate, Result, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = readonly [start: number, end: number];

interface ContainsWords {
    (phrase: string): (text: string) => boolean;
    (text: string, phrase: string): boolean;
}

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly sensitivity?: Intl.CollatorOptions['sensitivity'];
    readonly outOfOrder?: number;
}> {
    // --- [CACHES]

    static readonly #collator = Function.memoize((self: Query) => new Intl.Collator(self.locales, { usage: 'search', sensitivity: self.sensitivity ?? 'base', ignorePunctuation: true }));
    static readonly #sortCollator = Function.memoize((self: Query) => new Intl.Collator(self.locales, { usage: 'sort', sensitivity: self.sensitivity ?? 'base', numeric: true }));
    static readonly #segmenter = Function.memoize((self: Query) => new Intl.Segmenter(self.locales, { granularity: 'word' }));
    static readonly #fuzzy = Function.memoize(
        (self: Query) =>
            new UFuzzy({
                intraMode: 1,
                unicode: true,
                interSplit: globalThis.String.raw`[^\p{L}\p{Nd}']+`,
                interBound: globalThis.String.raw`[^\p{L}\p{Nd}]`,
                intraSplit: globalThis.String.raw`\p{Ll}\p{Lu}`,
                intraBound: globalThis.String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`,
                intraChars: globalThis.String.raw`[\p{L}\p{Nd}']`,
                toLower: String.toLowerCase,
                toUpper: String.toUpperCase,
                compare: self.order,
            }),
    );

    // --- [DEFAULTS]

    static readonly default = new Query({});
    static readonly Equivalence = Query.default.equivalence;
    static readonly Order = Query.default.order;
    static readonly fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gu, ''));
    static readonly words = Query.default.words;
    static readonly containsWords = Query.default.containsWords;
    static readonly index = Query.default.index;
    static readonly rank = Query.default.rank;

    // --- [OPERATIONS]

    readonly equivalence: Equivalence.Equivalence<string> = Equivalence.make((left, right) => Query.#collator(this).compare(left, right) === 0);
    readonly order: Order.Order<string> = Order.make((left, right) => Order.Number(Query.#sortCollator(this).compare(left, right), 0));
    readonly words = (text: string): readonly string[] =>
        Iterator.from(Query.#segmenter(this).segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment)
            .toArray();
    readonly containsWords: ContainsWords = makeContainsWords(this.equivalence, this.words);
    readonly index = <A>(candidates: readonly A[], names: (candidate: A) => readonly string[]) => {
        const entries = candidates.flatMap((item, owner) => names(item).map((name) => ({ owner, item, name })));
        const haystack = entries.map(({ name }) => Query.fold(name));
        const limit = this.outOfOrder ?? 3;
        const search = (query: string): readonly { readonly hit: number; readonly raw: readonly number[] | undefined }[] => {
            const runFuzzy = () => {
                const [filtered, info, order] = Query.#fuzzy(this).search(haystack, Query.fold(query), limit, Number.POSITIVE_INFINITY);
                return Option.fromNullOr(filtered).pipe(
                    Option.filter((hits) => Array.isReadonlyArrayNonEmpty(hits)),
                    Option.match({
                        onNone: Array.empty,
                        onSome: (hits) => (info === null ? hits.map((hit) => ({ hit, raw: undefined })) : order.map((position) => ({ hit: Array.getUnsafe(info.idx, position), raw: Array.getUnsafe(info.ranges, position) }))),
                    }),
                );
            };
            return Array.isReadonlyArrayNonEmpty(entries) ? runFuzzy() : [];
        };
        return {
            rank: (query: string): readonly A[] => (String.isEmpty(String.trim(query)) ? candidates : Array.dedupe(search(query).map(({ hit }) => Array.getUnsafe(entries, hit).owner)).map((owner) => Array.getUnsafe(candidates, owner))),
            matches: (query: string): readonly { readonly item: A; readonly name: string; readonly ranges: readonly Span[] }[] =>
                String.isEmpty(String.trim(query))
                    ? []
                    : Array.getSomes(
                          Array.mapAccum(search(query), HashSet.empty<number>(), (seen, { hit, raw }) => {
                              const { owner, item, name } = Array.getUnsafe(entries, hit);
                              return HashSet.has(seen, owner) ? ([seen, Option.none()] as const) : ([HashSet.add(seen, owner), Option.some({ item, name, ranges: resolveMatchRanges(name, raw) })] as const);
                          })[1],
                      ),
        } as const;
    };
    readonly rank = <A>(query: string, candidates: readonly A[], names: (candidate: A) => readonly string[]): readonly A[] => (String.isEmpty(String.trim(query)) ? candidates : this.index(candidates, names).rank(query));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeContainsWords = (equivalence: Equivalence.Equivalence<string>, words: (text: string) => readonly string[]): ContainsWords => {
    const sameWords = Equivalence.Array(equivalence);
    const compile = (phrase: string): ((text: string) => boolean) => {
        const wanted = words(phrase);
        return Array.isReadonlyArrayNonEmpty(wanted) ? (text: string) => equivalence(text, phrase) || Array.window(words(text), wanted.length).some((run) => sameWords(run, wanted)) : Function.constFalse;
    };
    function contains(phrase: string): (text: string) => boolean;
    function contains(text: string, phrase: string): boolean;
    function contains(first: string, second?: string): boolean | ((text: string) => boolean) {
        return Predicate.isString(second) ? compile(second)(first) : compile(first);
    }
    return contains;
};

const foldCodePointSpans = (name: string): readonly Span[] =>
    Array.reduce([...name], { offset: 0, spans: Array.empty<Span>() }, ({ offset, spans }, glyph) => {
        const next = offset + glyph.length;
        const piece = Query.fold(glyph);
        const updated =
            piece.length > 0
                ? [...spans, ...Array.replicate<Span>([offset, next], piece.length)]
                : Option.match(Array.last(spans), {
                      onNone: () => spans,
                      onSome: ([start]) => [...Array.dropRight(spans, 1), [start, next] as const],
                  });
        return { offset: next, spans: updated };
    }).spans;

const resolveMatchRanges = (name: string, raw: readonly number[] | undefined): readonly Span[] =>
    Option.fromUndefinedOr(raw).pipe(
        Option.filter(Array.isReadonlyArrayNonEmpty),
        Option.match({
            onNone: Array.empty<Span>,
            onSome: (pairs) => {
                const spans = foldCodePointSpans(name);
                const resolved = Array.filterMap(Array.chunksOf(pairs, 2), ([from, to]) =>
                    to === undefined || to <= from
                        ? Result.failVoid
                        : Option.all([Array.get(spans, from), Array.get(spans, to - 1)]).pipe(
                              Option.map(([first, last]): Span => [first[0], last[1]]),
                              Result.fromOption(Function.constVoid),
                          ),
                );
                return Array.reduce(resolved, Array.empty<Span>(), (merged, [start, end]) =>
                    Option.match(Array.last(merged), {
                        onNone: () => [[start, end] as const],
                        onSome: ([previousStart, previousEnd]) => (start <= previousEnd ? [...Array.dropRight(merged, 1), [previousStart, Math.max(previousEnd, end)] as const] : [...merged, [start, end] as const]),
                    }),
                );
            },
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
