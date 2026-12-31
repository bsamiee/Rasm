import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/intl/digits';
import { Array, Data, Equivalence, Function, MutableRef, Number, Option, Order, Predicate, Record, RegExp, Result, String, Struct, UndefinedOr } from 'effect';
import { Grammar } from '#/grammar';

// --- [VALUES] --------------------------------------------------------------------------

const BOUNDS = { anywhere: [0, 0], start: [1, 0], word: [1, 1] } as const;
const IGNORED = { base: { case: true, marks: true }, accent: { case: true, marks: false }, case: { case: false, marks: true }, variant: { case: false, marks: false } } as const satisfies Record.ReadonlyRecord<NonNullable<Intl.CollatorOptions['sensitivity']>, { readonly case: boolean; readonly marks: boolean }>;
const KEYBOARD_FORMS: Record.ReadonlyRecord<string, string> = { ٱ: 'ا', ک: 'ك', ہ: 'ه', ە: 'ه', ی: 'ي' };
const MISSED = Number.Number.NEGATIVE_INFINITY;
const SCORES = { match: 16, exact: 20, prefix: 12, word: 8, left: 6, right: 4, together: 10, near: 16, gap: -2, ordered: 4 } as const;
const TYPOS = { minimum: 3, maximum: 32 } as const;
const UNFOUND = Number.Number.POSITIVE_INFINITY;

const RANGE_ORDER = Order.Tuple([Number.Order, Number.Order]);

const PART = /[\p{L}\p{Nd}](?:(?!(?<=\p{Ll})\p{Lu}|\p{Lu}\p{Ll})[\p{L}\p{M}\p{Nd}'’])*/gv;
const SHAPE_CHANGE = /^(?:\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu})$/v;
const WITHIN_WORD = /^[\p{L}\p{Nd}]{2}$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Range = readonly [start: number, end: number];
type Alignment = { readonly range: Range; readonly score: number; readonly previous: Alignment } | undefined;
type FieldMatch = { readonly ranges: readonly Range[]; readonly fragments?: readonly Range[]; readonly score?: number };
type Occurrences = readonly FieldMatch[];
type MatchMethod = (needle: string, rows: readonly Pick<Row<unknown>, 'texts'>[]) => { readonly isCandidate: (row: Pick<Row<unknown>, 'lower'>) => boolean; readonly locate: (text: FieldText) => FieldMatch };

interface FieldText {
    readonly field: { readonly name: string; readonly weight: number; readonly bound: readonly [start: number, end: number]; readonly initials: boolean; readonly typos: boolean; readonly omissions: boolean };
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
    readonly matches: readonly Occurrences[];
}

const byLetters =
    (enabled: (field: FieldText['field']) => boolean, locate: (text: FieldText, letters: Array.NonEmptyReadonlyArray<string>) => FieldMatch): MatchMethod =>
    (needle) => {
        const letters = /^[\p{L}\p{Nd}]{2,}$/v.test(needle) ? [...needle] : [];
        return {
            isCandidate: ({ lower }) => letters.length > 0 && needle.length <= lower.length,
            locate: (text): FieldMatch => {
                const fits = enabled(text.field) && needle.length <= text.lower.length && letters.reduce((from, letter) => (from === UNFOUND ? from : afterNext(text.lower, letter, from)), 0) !== UNFOUND;
                const found = fits && Array.isReadonlyArrayNonEmpty(letters) ? locate(text, letters) : { ranges: [] };
                const { ranges } = found;
                return Array.isReadonlyArrayNonEmpty(ranges) ? { ...found, ranges: [[ranges[0][0], Array.lastNonEmpty(ranges)[1]]], fragments: ranges } : found;
            },
        };
    };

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
    readonly #equivalence = Equivalence.make((left: string, right: string) => this.#collator.compare(ofKeyboard(left), ofKeyboard(right)) === 0);

    get equivalence() {
        return this.#equivalence;
    }

    // --- [FOLDING]

    fold(text: string): string {
        return this.#cased(this.#unify(text));
    }

    #unify(text: string): string {
        return /^\p{ASCII}*$/v.test(text) ? text : Digits.fold(text.normalize('NFKD').replaceAll(this.#ignores.marks ? /[\p{Cf}\p{M}]/gv : /\p{Cf}/gv, '')).replaceAll(/[\p{L}--[\p{ASCII}\p{sc=Han}]]/gv, this.#letter);
    }

    readonly #cased = (text: string) => (this.#ignores.case ? text.toLowerCase().replaceAll('ς', 'σ') : text);

    readonly #letter = (letter: string): string => {
        const lower = letter.toLowerCase();
        const baseLetter = this.#letters.get(lower) ?? Option.getOrUndefined(Array.findFirst(this.#letters.values(), (candidate) => this.equivalence(candidate, lower))) ?? lower;
        this.#letters.set(lower, baseLetter);
        return letter === lower ? baseLetter : baseLetter.toUpperCase();
    };

    #toSource(text: FieldText, ranges: readonly Range[]): readonly Range[] {
        const units = ranges.length === 0 ? undefined : this.#offsets(text)?.source;
        return mergeRanges(
            units === undefined
                ? ranges
                : ranges.flatMap(([from, to]) => {
                      const first = units[from];
                      const last = units[Math.min(units.length, to) - 1];
                      return first === undefined || last === undefined || from >= to ? [] : [[first[0], last[1]] as const];
                  }),
        );
    }

    #offsets(text: FieldText) {
        return text.foldedText === text.source && text.lower.length === text.source.length ? undefined : this.#clusters(text);
    }

    readonly #clusters = Function.memoize(({ source }: FieldText) => {
        const [, clusters] = Array.mapAccum(this.#graphemes.segment(source), 0, (offset, { index, segment }) => {
            const { length } = this.fold(segment);
            return [offset + length, { index, offset, length, range: [index, index + segment.length] as const }] as const;
        });
        return { folded: new Map(clusters.map(({ index, offset }) => [index, offset] as const)), source: clusters.flatMap(({ length, range }) => globalThis.Array.from({ length }, () => range)) };
    });

    // --- [WORDS]

    containsWords(phrase: string): Predicate.Predicate<string> {
        const containsSequence = Array.containsWith(Equivalence.Array(Equivalence.mapInput(this.equivalence, ({ word }: { readonly word: string }) => word)));
        const phraseWords = this.#words(phrase).filter(Array.isReadonlyArrayNonEmpty);
        return (text) => phraseWords.length > 0 && (this.equivalence(text, phrase) || this.#words(text).some((words) => phraseWords.some((sequence) => containsSequence(Array.window(words, sequence.length), sequence))));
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
            { readonly value: (item: A) => string | readonly string[]; readonly weight?: number; readonly bound?: keyof typeof BOUNDS; readonly initials?: boolean; readonly typos?: boolean; readonly omissions?: boolean; readonly aliases?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }
        >;
        readonly grammar?: Pick<Grammar<A, S, Field, G>, 'scopes' | 'flags'>;
        readonly ordered?: boolean;
        readonly tieBreaker?: (item: A, position: number) => number;
    }): (items: readonly A[], query: string | ReturnType<Grammar<A, S, Field, G>['parse']>) => readonly { readonly item: A; readonly score: number; readonly ranges: (field: Field, position?: number) => readonly Range[] }[] {
        const grammar = UndefinedOr.map(grammarOptions, (rows) => new Grammar<A, S, Field, G>({ ...rows, fields }));
        const entries = Record.toEntries(fields);
        const searchable: ReadonlySet<string> = new Set(entries.flatMap(([name, field]) => (field.matches === undefined ? [name] : [])));
        const readers = entries.map(([name, { value, weight = 1, bound = 'anywhere', initials = true, typos = true, omissions = false }]) => ({ value, field: { name, weight, bound: BOUNDS[bound], initials, typos, omissions } }));
        const termMethods: readonly MatchMethod[] = [exact, this.#joined, this.#misspelled, this.#abbreviated, ...(readers.some(({ field }) => field.omissions) ? [this.#shortened] : [])];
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
                tokens.flatMap((span) => (span._tag === 'Term' || span._tag === 'Phrase' ? [{ methods: span._tag === 'Term' ? termMethods : [exact], literal: span.value, needle: this.fold(span._tag === 'Term' ? span.value.replace(/^-+/v, '') : span.value) }] : [])).filter(({ needle }) => String.isNonEmpty(needle)),
                Equivalence.mapInput(String.Equivalence, Struct.get('needle')),
            );
            const constraints = [...filters.filter(({ key }) => searchable.has(key)).map(({ key, value, negated: isExcluded }) => ({ key, isExcluded, needle: this.fold(value) })), ...negated.map((value) => ({ key: undefined, isExcluded: true, needle: this.fold(value) }))];
            const filteredRows: readonly Row<A>[] = rows.filter(
                ({ item, texts }) => (grammar?.accepts(item, { scopes, filters }) ?? true) && constraints.every(({ key, isExcluded, needle }) => (needle.length > 0 && texts.some(({ field, lower }) => (key === undefined || field.name === key) && lower.includes(needle))) !== isExcluded),
            );
            return Array.reduce(needles, filteredRows, (matchedRows, { needle, methods }) => this.#matchTerms(matchedRows, needle, methods))
                .filter(({ texts, matches }) => !ordered || (needles.length === 0 ? texts.length > 0 : matches.some(inOrder)))
                .map((row) => ({
                    ...row,
                    score:
                        row.score +
                        (needles.length < 2
                            ? 0
                            : Math.max(
                                  0,
                                  best(row.texts, ({ field }, index) => this.#rateTogether(field.weight, row.matches[index] ?? [])),
                              )),
                    literalMatches: needles.filter(({ literal }) => row.texts.some(({ source }) => source.includes(literal))).length,
                }))
                .toSorted((left, right) => left.tier - right.tier || right.score - left.score || right.tieBreaker - left.tieBreaker || right.literalMatches - left.literalMatches || left.position - right.position)
                .map(({ item, score, texts, matches }) => ({
                    item,
                    score,
                    ranges: (field: Field, position = 0) => {
                        const index = texts.findIndex((candidate) => candidate.field.name === field && candidate.position === position);
                        const text = texts[index];
                        return text === undefined ? [] : this.#toSource(text, [...(matches[index] ?? []).flatMap(({ fragments, ranges }) => fragments ?? ranges), ...constraints.flatMap(({ key, isExcluded, needle }) => (key === field && !isExcluded ? rangesOf(text.lower, needle) : []))]);
                    },
                }));
        };
        const listOf = Function.memoize((items: readonly A[]) => ({
            rows: items.map((item, position): Row<A> => ({ item, position, tieBreaker: tieBreaker(item, position), ...(Predicate.isObjectOrArray(item) ? readOnce(item) : readItem(item)), score: 0, tier: 0, matches: [] })),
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
                const matches = isCandidate(row) ? row.texts.map(locate) : [];
                const score = best(matches, (found, index) => this.#rate(Array.getUnsafe(row.texts, index), found));
                return score === MISSED ? Result.fail(row) : Result.succeed({ ...row, score: row.score + score, tier: row.tier + tier, matches: matches.map((found, index) => [...(row.matches[index] ?? []), found]) });
            });
            return [remaining, scored];
        });
        return matched.flat();
    }

    #rate({ field: { bound, weight }, foldedText }: FieldText, { ranges, fragments, score }: FieldMatch): number {
        return (
            score ??
            best(ranges, ([start, end]) => {
                const before = breakAt(foldedText, start);
                const after = breakAt(foldedText, end);
                const exact = fragments === undefined && end - start === foldedText.length ? this.#scores.exact : 0;
                return before < bound[0] || after < bound[1] ? MISSED : weight * (this.#start(start, before) + this.#end(after, before > 0) + exact);
            })
        );
    }

    #rateTogether(weight: number, matches: Occurrences): number {
        const { gap, near, ordered, together } = this.#scores;
        const sequence = inOrder(matches) ? ordered : 0;
        const rangesByLocator = matches.map(Struct.get('ranges'));
        return rangesByLocator.every(Array.isReadonlyArrayNonEmpty)
            ? best(rangesByLocator[0] ?? [], ([anchor]) => {
                  const nearestRanges = rangesByLocator.map((ranges) => ranges.reduce((nearest, range) => (Math.abs(range[0] - anchor) < Math.abs(nearest[0] - anchor) ? range : nearest)));
                  const between = Number.sumAll(Array.window(Array.sort(nearestRanges, RANGE_ORDER), 2).map(([[, end], [start]]) => Math.max(0, start - end - 1)));
                  return weight * (together + Math.max(0, near + between * gap) + sequence);
              })
            : MISSED;
    }

    #start(start: number, boundary: number): number {
        const { left, match, prefix } = this.#scores;
        return match + (boundary * left) / 2 + (start === 0 ? prefix : 0);
    }

    #end(boundary: number, startsWord: boolean): number {
        const { right, word } = this.#scores;
        return (boundary * right) / 2 + (startsWord && boundary > 0 ? word : 0);
    }

    // --- [METHODS]

    readonly #joined: MatchMethod = (needle) => {
        const letters = [...needle.replaceAll(/[\p{P}\p{Z}]+/gv, '')];
        const [first = '', ...rest] = letters.map(RegExp.escape);
        const pattern = Number.between(letters.length, { ...this.#typos, minimum: 2 }) ? new globalThis.RegExp(`${first}(?<![\\p{L}\\p{Nd}]${first})${rest.map((letter) => String.String.raw`[\p{P}\p{Z}]*${letter}`).join('')}`, 'gv') : undefined;
        return { isCandidate: ({ lower }) => pattern !== undefined && lower.search(pattern) !== -1, locate: ({ lower }) => ({ ranges: pattern === undefined ? [] : Array.fromIterable(lower.matchAll(pattern)).map(({ index, 0: { length } }) => [index, index + length] as const) }) };
    };

    readonly #misspelled: MatchMethod = (needle, rows) => {
        const words = Array.dedupe(Array.filter(this.#fuzzy.split(needle.replaceAll('"', ' ')), Predicate.isNotUndefined)).map((word) => ({ word, isFuzzy: Number.between(word.length, this.#typos) }));
        const texts = words.length > 1 || words.some(Struct.get('isFuzzy')) ? rows.flatMap((row) => row.texts.filter(({ field }) => field.typos)) : [];
        const terms = words.map(({ word, isFuzzy }) => (isFuzzy ? word : `"${word}"`));
        const haystack = texts.map(({ lower }) => lower);
        const candidates = Array.reduce(terms, Array.fromIterable(haystack.keys()), (remaining, term) => (remaining.length === 0 ? remaining : (this.#fuzzy.filter(haystack, term, remaining) ?? [])));
        const termRanges = candidates.length === 0 ? [] : terms.map((term) => this.#fuzzy.info(candidates, haystack, term).ranges);
        const rangesByText = new Map(candidates.map((candidate, order) => [texts[candidate], termRanges.flatMap((ranges) => Array.chunksOf(ranges[order] ?? [], 2)).map(([start, end = start]): Range => [start, end])] as const));
        return { isCandidate: () => rangesByText.size > 0, locate: (text) => ({ ranges: rangesByText.get(text) ?? [] }) };
    };

    readonly #abbreviated = byLetters(Struct.get('initials'), (text, letters) => {
        const run = Array.findFirst(this.#initials(text), (starts) => {
            const from = starts.findIndex((_, offset) => letters.every((letter, index) => text.lower.startsWith(letter, starts[offset + index] ?? text.lower.length)));
            return from === -1 ? Option.none<readonly number[]>() : Option.some(starts.slice(from, from + letters.length));
        });
        return { ranges: Array.zipWith(Option.getOrElse(run, Array.empty<number>), letters, (start, letter): Range => [start, start + letter.length]) };
    });

    readonly #shortened = byLetters(Struct.get('omissions'), ({ field, foldedText, lower }, [first, ...rest]) => {
        const { gap, together, word } = this.#scores;
        const scoreAt = (path: Alignment, start?: number) => (path === undefined ? MISSED : path.score + (start === undefined ? 0 : (start - path.range[1]) * gap));
        const better = (left: Alignment, right: Alignment, start?: number) => (scoreAt(left, start) >= scoreAt(right, start) ? left : right);
        const offsets = Array.scan(rest, first.length, (offset, letter) => offset + letter.length);
        const omissions = lower.length - Array.lastNonEmpty(offsets);
        const opening = Array.makeBy(omissions + 1, (start): Alignment => {
            const before = lower.startsWith(first, start) ? breakAt(foldedText, start) : 0;
            return before > 0 ? { range: [start, start + first.length], score: this.#start(start, before), previous: undefined } : undefined;
        });
        const closing = Array.zip(rest, offsets).reduce<readonly Alignment[]>((previous, [letter, offset]) => {
            const [, next] = Array.mapAccum(previous, undefined, (reached: Alignment, adjacent, skipped): readonly [Alignment, Alignment] => {
                const start = offset + skipped;
                const extend = (path: Alignment, bonus: number): Alignment => path && { range: [start, start + letter.length], score: scoreAt(path, start) + bonus, previous: path };
                const nextLetter = lower.startsWith(letter, start) ? better(extend(reached, breakAt(foldedText, start) > 0 ? word : 0), extend(adjacent, together)) : undefined;
                return [better(reached, adjacent, start), nextLetter];
            });
            return next;
        }, opening);
        const bestPath = closing.reduce<Alignment>((best, path) => {
            const after = path === undefined ? 0 : breakAt(foldedText, path.range[1]);
            return path === undefined || after < field.bound[1] ? best : better(best, { ...path, score: field.weight * (path.score + this.#end(after, true)) });
        }, undefined);
        const ranges = Array.unfold(bestPath, (path) => (path === undefined ? Option.none() : Option.some([path.range, path.previous] as const)));
        return { ranges: ranges.toReversed(), score: bestPath?.score ?? MISSED };
    });

    readonly #initials = Function.memoize((text: FieldText) => {
        const offsets = this.#offsets(text)?.folded;
        return this.#words(text.source).map((words) => words.map(({ index }) => (offsets === undefined ? index : (offsets.get(index) ?? this.fold(text.source.slice(0, index)).length))));
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const afterNext = (text: string, letter: string, from: number) => {
    const index = text.indexOf(letter, from);
    return index === -1 ? UNFOUND : index + letter.length;
};

const best = <A>(values: readonly A[], rate: (value: A, index: number) => number): number => values.reduce((top, value, index) => Math.max(top, rate(value, index)), MISSED);

const breakAt = (text: string, offset: number) => {
    const pair = text.slice(Math.max(0, offset - 1), offset + 1);
    return WITHIN_WORD.test(pair) ? Number.Number(SHAPE_CHANGE.test(pair)) : 2;
};

const exact = (needle: string): ReturnType<MatchMethod> => ({ isCandidate: ({ lower }) => lower.includes(needle), locate: ({ lower }) => ({ ranges: rangesOf(lower, needle) }) });

const inOrder = (matches: Occurrences) => matches.reduce((offset, { ranges }) => ranges.find(([start]) => start >= offset)?.[1] ?? UNFOUND, 0) !== UNFOUND;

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

const rangesOf = (text: string, needle: string): readonly Range[] => Array.unfold(needle === '' ? -1 : text.indexOf(needle), (start) => (start === -1 ? Option.none() : Option.some([[start, start + needle.length] as const, text.indexOf(needle, start + needle.length)] as const)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchMatcher };
