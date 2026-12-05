import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Data, Equivalence, Function, Order } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly sensitivity?: Intl.CollatorOptions['sensitivity'];
    readonly outOfOrder?: number;
}> {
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
    static readonly default = new Query({});
    static readonly Equivalence = Query.default.equivalence;
    static readonly Order = Query.default.order;
    static readonly fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gu, ''));
    static readonly words = Query.default.words;
    static readonly containsWords = Query.default.containsWords;
    static readonly index = Query.default.index;
    static readonly rank = Query.default.rank;

    readonly equivalence: Equivalence.Equivalence<string> = Equivalence.make((left, right) => Query.#collator(this).compare(left, right) === 0);
    readonly order: Order.Order<string> = Order.make((left, right) => Order.Number(Query.#sortCollator(this).compare(left, right), 0));
    readonly words = (text: string): readonly string[] =>
        Iterator.from(Query.#segmenter(this).segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment)
            .toArray();
    readonly containsWords: {
        (phrase: string): (text: string) => boolean;
        (text: string, phrase: string): boolean;
    } = (() => {
        const { equivalence, words } = this;
        const sameWords = Equivalence.Array(equivalence);
        function contains(phrase: string): (text: string) => boolean;
        function contains(text: string, phrase: string): boolean;
        function contains(first: string, second?: string): boolean | ((text: string) => boolean) {
            const direct = typeof second === 'string';
            const phrase = direct ? second : first;
            const wanted = words(phrase);
            if (wanted.length === 0) {
                return direct ? false : Function.constFalse;
            }
            const test = (text: string): boolean => equivalence(text, phrase) || Array.window(words(text), wanted.length).some((run) => sameWords(run, wanted));
            return direct ? test(first) : test;
        }
        return contains;
    })();
    readonly index = <A>(candidates: readonly A[], names: (candidate: A) => readonly string[]) => {
        const entries = candidates.flatMap((item, owner) => names(item).map((name) => ({ owner, item, name })));
        const haystack = entries.map(({ name }) => Query.fold(name));
        const limit = this.outOfOrder ?? 3;
        const search = (query: string) => {
            if (entries.length === 0) {
                return [].values();
            }
            const [filtered, info, order] = Query.#fuzzy(this).search(haystack, Query.fold(query), limit, Number.POSITIVE_INFINITY);
            if (filtered === null || filtered.length === 0) {
                return [].values();
            }
            return info === null ? filtered.values().map((hit) => ({ hit, raw: undefined })) : order.values().map((position) => ({ hit: Array.getUnsafe(info.idx, position), raw: Array.getUnsafe(info.ranges, position) }));
        };
        return {
            rank: (query: string): readonly A[] =>
                query.trim() === ''
                    ? candidates
                    : new Set(search(query).map(({ hit }) => Array.getUnsafe(entries, hit).owner))
                          .values()
                          .map((owner) => Array.getUnsafe(candidates, owner))
                          .toArray(),
            matches: (query: string): readonly { readonly item: A; readonly name: string; readonly ranges: readonly (readonly [start: number, end: number])[] }[] => {
                if (query.trim() === '') {
                    return [];
                }
                const seen = new Set<number>();
                return search(query)
                    .flatMap(({ hit, raw }) => {
                        const { owner, item, name } = Array.getUnsafe(entries, hit);
                        if (seen.has(owner)) {
                            return [];
                        }
                        seen.add(owner);
                        const ranges: [start: number, end: number][] = [];
                        if (raw === undefined || raw.length === 0) {
                            return [{ item, name, ranges }];
                        }
                        const spans: [number, number][] = [];
                        [...name].reduce((offset, glyph) => {
                            const next = offset + glyph.length;
                            const piece = Query.fold(glyph);
                            const last = spans.at(-1);
                            if (piece.length > 0) {
                                spans.push(...Array.replicate<[number, number]>([offset, next], piece.length));
                            } else if (last !== undefined) {
                                last[1] = next;
                            }
                            return next;
                        }, 0);
                        Array.chunksOf(raw, 2).forEach(([from, to]) => {
                            if (to === undefined || to <= from) {
                                return;
                            }
                            const first = spans[from];
                            const last = spans[to - 1];
                            if (first === undefined || last === undefined) {
                                return;
                            }
                            const previous = ranges.at(-1);
                            if (previous !== undefined && first[0] <= previous[1]) {
                                previous[1] = Math.max(previous[1], last[1]);
                            } else {
                                ranges.push([first[0], last[1]]);
                            }
                        });
                        return [{ item, name, ranges }];
                    })
                    .toArray();
            },
        } as const;
    };
    readonly rank = <A>(query: string, candidates: readonly A[], names: (candidate: A) => readonly string[]): readonly A[] => (query.trim() === '' ? candidates : this.index(candidates, names).rank(query));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
