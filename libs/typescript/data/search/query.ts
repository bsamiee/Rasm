import UFuzzy from '@leeoniya/ufuzzy';
import { Array, Equivalence } from 'effect';
import { Digits } from '#/digits';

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
    const haystack = candidates.flatMap((candidate) => names(candidate).map((name) => ({ candidate, name: folded(name) })));
    const [matches, info, order] = FUZZY.search(
        haystack.map(({ name }) => name),
        folded(query),
        0,
        Number.POSITIVE_INFINITY,
    );
    if (matches === null) {
        return candidates;
    }
    const hits = info === null ? matches : order.map((position) => Array.getUnsafe(info.idx, position));
    return [...new Set(hits.map((hit) => Array.getUnsafe(haystack, hit).candidate))];
};

const Query = { rank, Equivalence: Equivalence.make((left: string, right: string) => COLLATOR.compare(left, right) === 0) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
