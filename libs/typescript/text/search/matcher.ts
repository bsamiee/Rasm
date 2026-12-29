import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/intl/digits';
import { Array, Data, Equivalence, Function, MutableRef, Number, Option, Order, Predicate, Record, RegExp, Result, String, Struct, UndefinedOr } from 'effect';
import { Grammar } from '#/grammar';

// --- [VALUES] --------------------------------------------------------------------------

const BOUNDS = { anywhere: [0, 0], start: [1, 0], word: [1, 1] } as const;
const KEYBOARD_FORMS: Record.ReadonlyRecord<string, string> = { ٱ: 'ا', ک: 'ك', ہ: 'ه', ە: 'ه', ی: 'ي' };
const IGNORED = { base: { case: true, marks: true }, accent: { case: true, marks: false }, case: { case: false, marks: true }, variant: { case: false, marks: false } } as const satisfies Record.ReadonlyRecord<NonNullable<Intl.CollatorOptions['sensitivity']>, { readonly case: boolean; readonly marks: boolean }>;
const MISSED = Number.Number.NEGATIVE_INFINITY;
const SCORES = { match: 16, exact: 20, prefix: 12, word: 8, left: 6, right: 4, together: 10, near: 16, gap: -2, ordered: 4 } as const;
const UNFOUND = Number.Number.POSITIVE_INFINITY;
const TYPOS = { minimum: 3, maximum: 32 } as const;
const PART = /[\p{L}\p{Nd}](?:(?!(?<=\p{Ll})\p{Lu}|\p{Lu}\p{Ll})[\p{L}\p{M}\p{Nd}'’])*/gv;
const SHAPE_CHANGE = /^(?:\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu})$/v;
const WITHIN_WORD = /^[\p{L}\p{Nd}]{2}$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Range = readonly [start: number, end: number];
type Locate = (text: FieldText) => readonly Range[];
type MatchMethod = (needle: string, rows: readonly Pick<Row<unknown>, 'texts'>[]) => { readonly isCandidate: (row: Pick<Row<unknown>, 'lower'>) => boolean; readonly locate: Locate };

interface FieldText {
    readonly field: { readonly name: string; readonly weight: number; readonly bound: readonly [start: number, end: number]; readonly initials: boolean; readonly typos: boolean };
    readonly position: number;
    readonly source: string;
    readonly foldedText: string;
    readonly lower: string;
}

interface Row<out A> {
    readonly item: A;
    readonly position: number;
    readonly tieBreaker: number;
    readonly texts: readonly FieldText[];
    readonly lower: string;
    readonly score: number;
    readonly tier: number;
    readonly locators: readonly Locate[];
}

class SearchMatcher extends Data.Class<{ readonly locales?: Intl.LocalesArgument; readonly sensitivity?: Intl.CollatorOptions['sensitivity']; readonly scores?: { readonly [K in keyof typeof SCORES]?: number }; readonly typos?: { readonly [K in keyof typeof TYPOS]?: number } }> {
    static readonly default = new SearchMatcher({});
    static readonly segments = (text: string, ranges: Iterable<Range>): readonly { readonly text: string; readonly matched: boolean }[] => {
        const bounds = { minimum: 0, maximum: text.length };
        const cuts = mergeRanges(Array.fromIterable(ranges).map(([start, end]) => [Number.clamp(start, bounds), Number.clamp(end, bounds)] as const)).flat();
        return Array.window([0, ...cuts, text.length], 2).flatMap(([start, end], index) => (start < end ? [{ text: text.slice(start, end), matched: index % 2 === 1 }] : []));
    };

    readonly #scores = { ...SCORES, ...this.scores };
    readonly #typos = { ...TYPOS, ...this.typos };
    readonly #ignores = IGNORED[this.sensitivity ?? 'base'];
    readonly #collator = new Intl.Collator(this.locales, { usage: 'search', sensitivity: this.sensitivity ?? 'base', ignorePunctuation: true });
    readonly #graphemes = new Intl.Segmenter(this.locales, { granularity: 'grapheme' });
    readonly #segmenter = new Intl.Segmenter(this.locales, { granularity: 'word' });
    readonly #fuzzy = new UFuzzy({ intraMode: 1, unicode: true, interSplit: String.String.raw`[^\p{L}\p{Nd}']+`, intraSplit: null, intraBound: null, intraChars: String.String.raw`[\p{L}\p{Nd}']`, toLower: String.toLowerCase });
    readonly #letters = new Map(['', ...'abcdefghijklmnopqrstuvwxyz', 'ae', 'oe', 'ss', 'th', 'σ'].map((letter) => [letter, letter]));
    readonly #equals = (left: string, right: string) => this.#collator.compare(ofKeyboard(left), ofKeyboard(right)) === 0;

    // --- [WORDS]

    get equivalence() {
        return Equivalence.make(this.#equals);
    }

    fold(text: string): string {
        return this.#cased(this.#unify(text));
    }

    containsWords(phrase: string): Predicate.Predicate<string> {
        const containsSequence = Array.containsWith(Equivalence.Array(Equivalence.mapInput(this.equivalence, ({ word }: { readonly word: string }) => word)));
        const phraseWords = this.#words(phrase).filter(Array.isReadonlyArrayNonEmpty);
        return (text) => phraseWords.length > 0 && (this.#equals(text, phrase) || this.#words(text).some((words) => phraseWords.some((sequence) => containsSequence(Array.window(words, sequence.length), sequence))));
    }

    #words(text: string) {
        const words = Array.fromIterable(this.#segmenter.segment(text)).flatMap(({ index, isWordLike, segment }) => (isWordLike === true ? [{ index, word: segment }] : []));
        return [words, Array.fromIterable(text.matchAll(PART)).map(({ index, 0: word }) => ({ index, word }))];
    }

    // --- [RANKING]

    rank<A, const Field extends string, S extends string = never, G extends string = never>({
        fields,
        grammar: grammarOptions,
        ordered = false,
        tieBreaker = Function.constant(0),
    }: {
        readonly fields: Record.ReadonlyRecord<
            Field,
            { readonly value: (item: A) => string | readonly string[]; readonly weight?: number; readonly bound?: keyof typeof BOUNDS; readonly initials?: boolean; readonly typos?: boolean; readonly aliases?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }
        >;
        readonly grammar?: Pick<Grammar<A, S, Field, G>, 'scopes' | 'flags'>;
        readonly ordered?: boolean;
        readonly tieBreaker?: (item: A, position: number) => number;
    }): (items: readonly A[], query: string | ReturnType<Grammar<A, S, Field, G>['parse']>) => readonly { readonly item: A; readonly score: number; readonly ranges: (field: Field, position?: number) => readonly Range[] }[] {
        const grammar = UndefinedOr.map(grammarOptions, (rows) => new Grammar<A, S, Field, G>({ ...rows, fields }));
        const searchable: ReadonlySet<string> = new Set(Record.toEntries(fields).flatMap(([name, field]) => (field.matches === undefined ? [name] : [])));
        const readers = Record.toEntries(fields).map(([name, { value, weight = 1, bound = 'anywhere', initials = true, typos = true }]) => ({ value, field: { name, weight, bound: BOUNDS[bound], initials, typos } }));
        const readItem = (item: A) => {
            const texts = readers.flatMap(({ value, field }) =>
                Array.ensure(value(item)).map((source, position): FieldText => {
                    const foldedText = this.#unify(source);
                    return { field, position, source, foldedText, lower: this.#cased(foldedText) };
                }),
            );
            return { texts, lower: texts.map((text) => text.lower).join('\n') };
        };
        const readOnce = Function.memoize((item: A & object) => readItem(item));
        const search = (rows: readonly Row<A>[], query: string | ReturnType<Grammar<A, S, Field, G>['parse']>) => {
            const { filters, negated, scopes, tokens } = Predicate.isString(query) ? (grammar?.parse(query) ?? { filters: [], negated: [], scopes: [], tokens: query.split(/\s+/v).map((value) => ({ _tag: 'Term' as const, value })) }) : query;
            const needles = Array.dedupeWith(
                tokens.flatMap((span) => {
                    const isTerm = span._tag === 'Term';
                    const needle = isTerm || span._tag === 'Phrase' ? this.fold(isTerm ? span.value.replace(/^-+/v, '') : span.value) : '';
                    return needle === '' || !('value' in span) ? [] : [{ methods: isTerm ? [exact, this.#joined, this.#misspelled, this.#abbreviated] : [exact], literal: span.value, needle }];
                }),
                Equivalence.mapInput(String.Equivalence, Struct.get('needle')),
            );
            const negatedTerms = negated.map((value) => exact(this.fold(value)).locate);
            const filterFinders = filters.filter(({ key }) => searchable.has(key)).map(({ key, value, negated: isExcluded }) => ({ key, isExcluded, locate: exact(this.fold(value)).locate }));
            const filteredRows: readonly Row<A>[] = rows.filter(({ item, texts }) => {
                const containsMatch = (locate: Locate, key?: string) => texts.some((text) => (key === undefined || text.field.name === key) && locate(text).length > 0);
                return (grammar?.accepts(item, { scopes, filters }) ?? true) && filterFinders.every(({ key, isExcluded, locate }) => containsMatch(locate, key) !== isExcluded) && !negatedTerms.some((locate) => containsMatch(locate));
            });
            return Array.reduce(needles, filteredRows, (matchedRows, { needle, methods }) => this.#matchTerms(matchedRows, needle, methods))
                .filter(({ texts, locators }) => !ordered || texts.some((text) => inOrder(locators.map((locate) => locate(text)))))
                .map((row) => ({
                    ...row,
                    score:
                        row.score +
                        (row.locators.length < 2
                            ? 0
                            : Math.max(
                                  0,
                                  best(row.texts, (text) => this.#rateTogether(text, row.locators)),
                              )),
                    literalMatches: needles.filter(({ literal }) => row.texts.some(({ source }) => source.includes(literal))).length,
                }))
                .toSorted((left, right) => left.tier - right.tier || right.score - left.score || right.tieBreaker - left.tieBreaker || right.literalMatches - left.literalMatches || left.position - right.position)
                .map(({ item, score, texts, locators }) => ({
                    item,
                    score,
                    ranges: (field: Field, position = 0) => {
                        const text = texts.find((candidate) => candidate.field.name === field && candidate.position === position);
                        const fieldLocators = [...locators, ...filterFinders.filter(({ key, isExcluded }) => key === field && !isExcluded).map(Struct.get('locate'))];
                        return text === undefined ? [] : mergeRanges(this.#toSource(text, mergeRanges(fieldLocators.flatMap((locate) => locate(text)))));
                    },
                }));
        };
        const listOf = Function.memoize((items: readonly A[]) => ({
            rows: items.map((item, position): Row<A> => ({ item, position, tieBreaker: tieBreaker(item, position), ...(Predicate.isObjectOrArray(item) ? readOnce(item) : readItem(item)), score: 0, tier: 0, locators: [] })),
            latest: MutableRef.make<{ readonly query: unknown; readonly ranked: ReturnType<typeof search> } | undefined>(undefined),
        }));
        return (items, query) => {
            const { latest, rows } = listOf(items);
            const previous = MutableRef.get(latest);
            const ranked = previous?.query === query ? previous.ranked : search(rows, query);
            MutableRef.set(latest, { query, ranked });
            return ranked;
        };
    }

    #matchTerms<A>(rows: readonly Row<A>[], needle: string, methods: readonly MatchMethod[]): readonly Row<A>[] {
        const [, matched] = Array.mapAccum(methods, rows, (unmatched: readonly Row<A>[], method, tier) => {
            const { isCandidate, locate } = method(needle, unmatched);
            const [scored, remaining] = Array.partition(unmatched, (row) => {
                const score = isCandidate(row) ? best(row.texts, (text) => this.#rate(text, locate(text))) : MISSED;
                return score === MISSED ? Result.fail(row) : Result.succeed({ ...row, score: row.score + score, tier: row.tier + tier, locators: [...row.locators, locate] });
            });
            return [remaining, scored];
        });
        return matched.flat();
    }

    #rate({ field: { bound, weight }, foldedText }: FieldText, ranges: readonly Range[]): number {
        const { exact, left, match, prefix, right, word } = this.#scores;
        return best(ranges, ([start, end]) => {
            const leadingBreak = breakAt(foldedText, start);
            const trailingBreak = breakAt(foldedText, end);
            return leadingBreak < bound[0] || trailingBreak < bound[1] ? MISSED : weight * (match + (leadingBreak * left) / 2 + (trailingBreak * right) / 2 + (leadingBreak * trailingBreak > 0 ? word : 0) + (start === 0 ? prefix : 0) + (end - start === foldedText.length ? exact : 0));
        });
    }

    #rateTogether(text: FieldText, locators: readonly Locate[]): number {
        const { gap, near, ordered, together } = this.#scores;
        const rangesByLocator = locators.map((locate) => locate(text));
        const sequence = inOrder(rangesByLocator) ? ordered : 0;
        return rangesByLocator.every(Array.isReadonlyArrayNonEmpty)
            ? best(rangesByLocator[0] ?? [], ([anchor]) => {
                  const nearestRanges = rangesByLocator.map((ranges) => ranges.reduce((nearest, range) => (Math.abs(range[0] - anchor) < Math.abs(nearest[0] - anchor) ? range : nearest)));
                  const between = Number.sumAll(Array.window(Array.sort(nearestRanges, RANGE_ORDER), 2).map(([[, end], [start]]) => Math.max(0, start - end - 1)));
                  return text.field.weight * (together + Math.max(0, near + between * gap) + sequence);
              })
            : MISSED;
    }

    // --- [METHODS]

    readonly #joined: MatchMethod = (needle) => {
        const letters = [...needle.replaceAll(/[\p{P}\p{Z}]+/gv, '')];
        const [first = '', ...rest] = letters.map(RegExp.escape);
        const pattern = Number.between(letters.length, { ...this.#typos, minimum: 2 }) ? new globalThis.RegExp(`${first}(?<![\\p{L}\\p{Nd}]${first})${rest.map((letter) => String.String.raw`[\p{P}\p{Z}]*${letter}`).join('')}`, 'gv') : undefined;
        return { isCandidate: ({ lower }) => pattern !== undefined && lower.search(pattern) !== -1, locate: ({ lower }) => (pattern === undefined ? [] : Array.fromIterable(lower.matchAll(pattern)).map(({ index, 0: { length } }) => [index, index + length] as const)) };
    };

    readonly #misspelled: MatchMethod = (needle, rows) => {
        const words = Array.dedupe(Array.filter(this.#fuzzy.split(needle.replaceAll('"', ' ')), Predicate.isNotUndefined)).map((word) => ({ word, isFuzzy: Number.between(word.length, this.#typos) }));
        const texts = words.length > 1 || words.some(Struct.get('isFuzzy')) ? rows.flatMap((row) => row.texts.filter(({ field }) => field.typos)) : [];
        const terms = words.map(({ word, isFuzzy }) => (isFuzzy ? word : `"${word}"`));
        const haystack = texts.map(({ lower }) => lower);
        const candidates = Array.reduce(terms, Array.fromIterable(haystack.keys()), (remaining, term) => (remaining.length === 0 ? remaining : (this.#fuzzy.filter(haystack, term, remaining) ?? [])));
        const termRanges = candidates.length === 0 ? [] : terms.map((term) => this.#fuzzy.info(candidates, haystack, term).ranges);
        const rangesByText = new Map(candidates.map((candidate, order) => [texts[candidate], termRanges.flatMap((ranges) => Array.chunksOf(ranges[order] ?? [], 2)).map(([start, end = start]): Range => [start, end])] as const));
        return { isCandidate: () => rangesByText.size > 0, locate: (text) => rangesByText.get(text) ?? [] };
    };

    readonly #abbreviated: MatchMethod = (needle) => {
        const letters = /^[\p{L}\p{Nd}]{2,}$/v.test(needle) ? [...needle] : [];
        const isCandidate = ({ lower }: { readonly lower: string }) => letters.length > 0 && letters.reduce((from, letter) => afterNext(lower, letter, from), 0) !== UNFOUND;
        return {
            isCandidate,
            locate: (text) => {
                const run = Array.findFirst(text.field.initials && isCandidate(text) ? this.#initials(text) : [], (starts) => {
                    const from = starts.findIndex((_, offset) => letters.every((letter, index) => text.lower.startsWith(letter, starts[offset + index] ?? text.lower.length)));
                    return from === -1 ? Option.none() : Option.some(starts.slice(from, from + letters.length));
                });
                return Option.getOrElse(run, Array.empty<number>).map((start, index) => [start, start + (letters[index] ?? '').length] as const);
            },
        };
    };

    readonly #initials = Function.memoize(({ foldedText, source }: FieldText) => this.#words(source).map((words) => words.map(({ index }) => (foldedText === source ? index : this.#unify(source.slice(0, index)).length))));

    // --- [LETTERS]

    readonly #cased = (text: string) => (this.#ignores.case ? text.toLowerCase().replaceAll('ς', 'σ') : text);

    readonly #letter = (letter: string): string => {
        const lower = letter.toLowerCase();
        const baseLetter = this.#letters.get(lower) ?? Array.fromIterable(this.#letters.values()).find((candidate) => this.#equals(candidate, lower)) ?? lower;
        this.#letters.set(lower, baseLetter);
        return letter === lower ? baseLetter : baseLetter.toUpperCase();
    };

    #unify(text: string): string {
        return /^\p{ASCII}*$/v.test(text) ? text : Digits.fold(text.normalize('NFKD').replaceAll(this.#ignores.marks ? /[\p{Cf}\p{M}]/gv : /\p{Cf}/gv, '')).replaceAll(/[\p{L}--[\p{ASCII}\p{sc=Han}]]/gv, this.#letter);
    }

    #toSource({ foldedText, source }: FieldText, ranges: readonly Range[]): readonly Range[] {
        const clusters =
            foldedText === source || ranges.length === 0
                ? []
                : Array.fromIterable(this.#graphemes.segment(source)).flatMap(({ index, segment }) =>
                      this.#unify(segment)
                          .split('')
                          .map(() => [index, index + segment.length] as const),
                  );
        return clusters.length === 0 ? ranges : ranges.flatMap(([from, to]) => Array.match(clusters.slice(from, to), { onEmpty: Array.empty<Range>, onNonEmpty: (matchedClusters) => [[Array.headNonEmpty(matchedClusters)[0], Array.lastNonEmpty(matchedClusters)[1]] as const] }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const RANGE_ORDER = Order.Tuple([Number.Order, Number.Order]);

const best = <A>(values: readonly A[], rate: (value: A) => number): number => values.reduce((top, value) => Math.max(top, rate(value)), MISSED);

const rangesOf = (text: string, needle: string): readonly Range[] => Array.unfold(needle === '' ? -1 : text.indexOf(needle), (start) => (start === -1 ? Option.none() : Option.some([[start, start + needle.length] as const, text.indexOf(needle, start + needle.length)] as const)));

const exact = (needle: string): ReturnType<MatchMethod> => ({ isCandidate: ({ lower }) => lower.includes(needle), locate: ({ lower }) => rangesOf(lower, needle) });

const breakAt = (text: string, offset: number) => {
    const pair = text.slice(Math.max(0, offset - 1), offset + 1);
    return WITHIN_WORD.test(pair) ? Number.Number(SHAPE_CHANGE.test(pair)) : 2;
};

const inOrder = (matches: readonly (readonly Range[])[]) => matches.reduce((offset, ranges) => ranges.find(([start]) => start >= offset)?.[1] ?? UNFOUND, 0) !== UNFOUND;

const afterNext = (text: string, letter: string, from: number) => {
    const index = text.indexOf(letter, from);
    return index === -1 ? UNFOUND : index + letter.length;
};

const mergeRanges = (ranges: readonly Range[]): readonly Range[] => {
    const sorted = Array.sort(
        ranges.filter(([start, end]) => start < end),
        RANGE_ORDER,
    );
    const furthestEnds = Array.scan(sorted, MISSED, (top, [, end]) => Math.max(top, end));
    const startIndices = sorted.flatMap(([start], index) => (start > (furthestEnds[index] ?? MISSED) ? [index] : []));
    return startIndices.map((index, order) => [sorted[index]?.[0] ?? 0, furthestEnds[startIndices[order + 1] ?? sorted.length] ?? 0]);
};

const ofKeyboard = (text: string) => text.normalize('NFKD').replaceAll(/\p{sc=Arabic}/gv, (letter) => KEYBOARD_FORMS[letter] ?? letter);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchMatcher };
