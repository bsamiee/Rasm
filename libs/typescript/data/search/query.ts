import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Data, Equivalence, Function, Order } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Range = readonly [start: number, end: number];
interface Match<A> {
    readonly item: A;
    readonly name: string;
    readonly ranges: readonly Range[];
}
interface Index<A> {
    readonly rank: (query: string) => readonly A[];
    readonly matches: (query: string) => readonly Match<A>[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FUZZY = new UFuzzy({
    intraMode: 1,
    unicode: true,
    interSplit: String.raw`[^\p{L}\p{Nd}']+`,
    interBound: String.raw`[^\p{L}\p{Nd}]`,
    intraSplit: String.raw`\p{Ll}\p{Lu}`,
    intraBound: String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`,
    intraChars: String.raw`[\p{L}\p{Nd}']`,
});
const DEFAULT_OUT_OF_ORDER = 3;

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{
    readonly locales?: Intl.LocalesArgument;
    readonly sensitivity?: Intl.CollatorOptions['sensitivity'];
    readonly outOfOrder?: number;
}> {
    static readonly #collator = Function.memoize((self: Query) => new Intl.Collator(self.locales, { usage: 'search', sensitivity: self.sensitivity ?? 'base', ignorePunctuation: true }));
    static readonly #sortCollator = Function.memoize((self: Query) => new Intl.Collator(self.locales, { usage: 'sort', sensitivity: self.sensitivity ?? 'base', numeric: true }));
    static readonly #segmenter = Function.memoize((self: Query) => new Intl.Segmenter(self.locales, { granularity: 'word' }));
    static readonly default = new Query({});
    static readonly Equivalence = Query.default.equivalence;
    static readonly Order = Query.default.order;
    static readonly fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gu, ''));
    static readonly words = (text: string): readonly string[] => Query.default.words(text);
    static readonly containsWords: {
        (phrase: string): (text: string) => boolean;
        (text: string, phrase: string): boolean;
    } = Function.dual(2, (text: string, phrase: string) => Query.default.containsWords(text, phrase));
    static readonly index = <A>(candidates: readonly A[], names: (candidate: A) => readonly string[]): Index<A> => Query.default.index(candidates, names);
    static readonly rank = <A>(query: string, candidates: readonly A[], names: (candidate: A) => readonly string[]): readonly A[] => Query.default.rank(query, candidates, names);

    readonly equivalence: Equivalence.Equivalence<string> = Equivalence.make((left, right) => Query.#collator(this).compare(left, right) === 0);
    readonly order: Order.Order<string> = Order.make((left, right) => {
        const delta = Query.#sortCollator(this).compare(left, right);
        if (delta < 0) {
            return -1;
        }
        return delta > 0 ? 1 : 0;
    });
    readonly words = (text: string): readonly string[] =>
        Iterator.from(Query.#segmenter(this).segment(text))
            .filter(({ isWordLike }) => isWordLike === true)
            .map(({ segment }) => segment)
            .toArray();
    readonly containsWords: {
        (phrase: string): (text: string) => boolean;
        (text: string, phrase: string): boolean;
    } = Function.dual(2, (text: string, phrase: string): boolean => {
        if (this.equivalence(text, phrase)) {
            return true;
        }
        const wanted = this.words(phrase);
        return wanted.length > 0 && Array.window(this.words(text), wanted.length).some((run) => Array.makeEquivalence(this.equivalence)(run, wanted));
    });
    readonly index = <A>(candidates: readonly A[], names: (candidate: A) => readonly string[]): Index<A> => {
        const entries = candidates.flatMap((item, owner) => names(item).map((name) => ({ owner, item, name, folded: Query.fold(name) })));
        const haystack = entries.map(({ folded }) => folded);
        const limit = this.outOfOrder ?? DEFAULT_OUT_OF_ORDER;
        const search = (query: string) => {
            const [filtered, info, order] = FUZZY.search(haystack, Query.fold(query), limit, Number.POSITIVE_INFINITY);
            return { hits: info === null ? filtered : order.map((position) => Array.getUnsafe(info.idx, position)), info, order };
        };
        return {
            rank: (query) => {
                if (query.trim() === '') {
                    return candidates;
                }
                const { hits } = search(query);
                return hits === null
                    ? []
                    : new Set(hits.map((hit) => Array.getUnsafe(entries, hit).owner))
                          .values()
                          .map((owner) => Array.getUnsafe(candidates, owner))
                          .toArray();
            },
            matches: (query) => {
                if (query.trim() === '') {
                    return [];
                }
                const { hits, info, order } = search(query);
                if (hits === null) {
                    return [];
                }
                const seen = new Set<number>();
                return hits.flatMap((hit, position) => {
                    const { owner, item, name } = Array.getUnsafe(entries, hit);
                    if (seen.has(owner)) {
                        return [];
                    }
                    seen.add(owner);
                    const raw = info === null ? [] : Array.getUnsafe(info.ranges, Array.getUnsafe(order, position));
                    return [{ item, name, ranges: mapRanges(name, raw) }];
                });
            },
        };
    };
    readonly rank = <A>(query: string, candidates: readonly A[], names: (candidate: A) => readonly string[]): readonly A[] => this.index(candidates, names).rank(query);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapRanges = (original: string, raw: readonly number[]): readonly Range[] => {
    if (raw.length === 0) {
        return [];
    }
    const { spans } = [...original].reduce<{ readonly offset: number; readonly spans: readonly Range[] }>(
        ({ offset, spans: current }, glyph) => {
            const next = offset + glyph.length;
            const piece = Query.fold(glyph);
            if (piece.length === 0) {
                const last = current.at(-1);
                return { offset: next, spans: last === undefined ? current : [...current.slice(0, -1), [last[0], next] as const] };
            }
            return { offset: next, spans: [...current, ...Array.replicate([offset, next] as const, piece.length)] };
        },
        { offset: 0, spans: [] },
    );
    return Array.chunksOf(raw, 2).reduce<readonly Range[]>((merged, [from, to]) => {
        if (from === undefined || to === undefined || to <= from) {
            return merged;
        }
        const first = spans[from];
        const last = spans[to - 1];
        if (first === undefined || last === undefined) {
            return merged;
        }
        const previous = merged.at(-1);
        return previous !== undefined && first[0] <= previous[1]
            ? [...merged.slice(0, -1), [previous[0], Math.max(previous[1], last[1])] as const]
            : [...merged, [first[0], last[1]] as const];
    }, []);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
