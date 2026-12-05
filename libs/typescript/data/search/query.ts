import UFuzzy from '@leeoniya/ufuzzy';
import { Array, Equivalence, Struct } from 'effect';
import { Digits } from '@rasm/format/digits';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLLATOR = new Intl.Collator(undefined, { usage: 'search', sensitivity: 'base', ignorePunctuation: true });
const FUZZY = new UFuzzy({
    intraMode: 1,
    unicode: true,
    interSplit: String.raw`[^\p{L}\p{Nd}']+`,
    interBound: String.raw`[^\p{L}\p{Nd}]`,
    intraSplit: String.raw`\p{Ll}\p{Lu}`,
    intraBound: String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`,
    intraChars: String.raw`[\p{L}\p{Nd}']`,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const folded = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gu, ''));

const rank = <A>(query: string, candidates: readonly A[], names: (candidate: A) => readonly string[]): readonly A[] => {
    const haystack = candidates.flatMap((candidate, index) => names(candidate).map((name) => ({ entry: [index, candidate] as const, name: folded(name) })));
    const [matches, info, order] = FUZZY.search(haystack.map(Struct.get('name')), folded(query), 0, Number.POSITIVE_INFINITY);
    const hits = info === null ? matches : order.map((position) => Array.getUnsafe(info.idx, position));
    return hits === null ? candidates : [...new Map(hits.map((hit) => Array.getUnsafe(haystack, hit).entry)).values()];
};

const Query = { rank, Equivalence: Equivalence.make((left: string, right: string) => COLLATOR.compare(left, right) === 0) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
