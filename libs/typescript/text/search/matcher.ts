import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/intl/digits';
import { Array, Data, Equivalence, Function, MutableRef, Number, Option, Order, Predicate, Record, RegExp, Result, String, Struct, UndefinedOr } from 'effect';
import { Grammar } from '#/grammar';

// --- [VALUES] --------------------------------------------------------------------------

const BOUNDS = { anywhere: [0, 0], start: [1, 0], word: [1, 1] } as const;
const KEYBOARD_FORMS: Record.ReadonlyRecord<string, string> = { ٱ: 'ا', ک: 'ك', ہ: 'ه', ە: 'ه', ی: 'ي' };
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
type Kind = (needle: string, rows: readonly Pick<Row<unknown>, 'texts'>[]) => { readonly within: (row: Pick<Row<unknown>, 'lower'>) => boolean; readonly locate: Locate };

interface FieldText {
    readonly field: { readonly name: string; readonly weight: number; readonly bound: readonly [start: number, end: number]; readonly initials: boolean; readonly typos: boolean };
    readonly position: number;
    readonly source: string;
    readonly folded: string;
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
    readonly found: readonly Locate[];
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
    readonly #ignores = { case: this.sensitivity !== 'case' && this.sensitivity !== 'variant', marks: this.sensitivity !== 'accent' && this.sensitivity !== 'variant' };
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
        const holds = Array.containsWith(Equivalence.Array(Equivalence.mapInput(this.equivalence, ({ word }: { readonly word: string }) => word)));
        const wanted = this.#words(phrase).filter(Array.isReadonlyArrayNonEmpty);
        return (text) => wanted.length > 0 && (this.#equals(text, phrase) || this.#words(text).some((words) => wanted.some((held) => holds(Array.window(words, held.length), held))));
    }

    #words(text: string) {
        const words = Array.fromIterable(this.#segmenter.segment(text)).flatMap(({ index, isWordLike, segment }) => (isWordLike === true ? [{ index, word: segment }] : []));
        return [words, Array.fromIterable(text.matchAll(PART)).map(({ index, 0: word }) => ({ index, word }))];
    }

    // --- [RANKING]

    rank<A, const Field extends string, S extends string = never, G extends string = never>({
        fields,
        grammar: given,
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
        const grammar = UndefinedOr.map(given, (rows) => new Grammar<A, S, Field, G>({ ...rows, fields }));
        const fieldsByName: ReadonlyMap<string, { readonly matches?: unknown }> = new Map(Record.toEntries(fields));
        const read = Record.toEntries(fields).map(([name, { value, weight = 1, bound = 'anywhere', initials = true, typos = true }]) => ({ value, field: { name, weight, bound: BOUNDS[bound], initials, typos } }));
        const readItem = (item: A) => {
            const texts = read.flatMap(({ value, field }) =>
                Array.ensure(value(item)).map((source, position): FieldText => {
                    const folded = this.#unify(source);
                    return { field, position, source, folded, lower: this.#cased(folded) };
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
                    return needle === '' || !('value' in span) ? [] : [{ tried: isTerm ? [exact, this.#joined, this.#misspelled, this.#abbreviated] : [exact], typed: span.value, needle }];
                }),
                Equivalence.mapInput(String.Equivalence, Struct.get('needle')),
            );
            const negatedTerms = negated.map((value) => exact(this.fold(value)).locate);
            const filterFinders = filters.filter(({ key }) => fieldsByName.get(key)?.matches === undefined && fieldsByName.has(key)).map(({ key, value, negated: excluded }) => ({ key, excluded, locate: exact(this.fold(value)).locate }));
            const admitted: readonly Row<A>[] = rows.filter(({ item, texts }) => {
                const holds = (locate: Locate, key?: string) => texts.some((text) => (key === undefined || text.field.name === key) && locate(text).length > 0);
                return (grammar?.accepts(item, { scopes, filters }) ?? true) && filterFinders.every(({ key, excluded, locate }) => holds(locate, key) !== excluded) && !negatedTerms.some((locate) => holds(locate));
            });
            return Array.reduce(needles, admitted, (held, { needle, tried }) => this.#matchTerms(held, needle, tried))
                .filter(({ texts, found }) => !ordered || texts.some((text) => inOrder(text, found)))
                .map((row) => ({
                    ...row,
                    score:
                        row.found.length < 2
                            ? row.score
                            : row.score +
                              Math.max(
                                  0,
                                  best(row.texts, (text) => this.#rateTogether(text, row.found)),
                              ),
                    typed: needles.filter(({ typed }) => row.texts.some(({ source }) => source.includes(typed))).length,
                }))
                .toSorted((left, right) => left.tier - right.tier || right.score - left.score || right.tieBreaker - left.tieBreaker || right.typed - left.typed || left.position - right.position)
                .map(({ item, score, texts, found }) => ({
                    item,
                    score,
                    ranges: (field: Field, position = 0) => {
                        const text = texts.find((held) => held.field.name === field && held.position === position);
                        const locates = [...found, ...filterFinders.filter(({ key, excluded }) => key === field && !excluded).map(Struct.get('locate'))];
                        return text === undefined ? [] : mergeRanges(this.#toSource(text, mergeRanges(locates.flatMap((locate) => locate(text)))));
                    },
                }));
        };
        const listOf = Function.memoize((items: readonly A[]) => ({
            rows: items.map((item, position): Row<A> => ({ item, position, tieBreaker: tieBreaker(item, position), ...(Predicate.isObjectOrArray(item) ? readOnce(item) : readItem(item)), score: 0, tier: 0, found: [] })),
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

    #matchTerms<A>(rows: readonly Row<A>[], needle: string, kinds: readonly Kind[]): readonly Row<A>[] {
        const [, matched] = Array.mapAccum(kinds, rows, (missed: readonly Row<A>[], kind, tier) => {
            const { within, locate } = kind(needle, missed);
            const [found, others] = Array.partition(missed, (row) => {
                const score = within(row) ? best(row.texts, (text) => this.#rate(text, locate(text))) : MISSED;
                return score === MISSED ? Result.fail(row) : Result.succeed({ ...row, score: row.score + score, tier: row.tier + tier, found: [...row.found, locate] });
            });
            return [others, found];
        });
        return matched.flat();
    }

    #rate({ field: { bound, weight }, folded }: FieldText, ranges: readonly Range[]): number {
        const { exact, left, match, prefix, right, word } = this.#scores;
        return best(ranges, ([start, end]) => {
            const before = breakAt(folded, start);
            const after = breakAt(folded, end);
            return before < bound[0] || after < bound[1] ? MISSED : weight * (match + (before * left) / 2 + (after * right) / 2 + (before * after > 0 ? word : 0) + (start === 0 ? prefix : 0) + (end - start === folded.length ? exact : 0));
        });
    }

    #rateTogether(text: FieldText, found: readonly Locate[]): number {
        const { gap, near, ordered, together } = this.#scores;
        const rangesByFinder = found.map((locate) => locate(text));
        const sequence = inOrder(text, found) ? ordered : 0;
        return rangesByFinder.every(Array.isReadonlyArrayNonEmpty)
            ? best(rangesByFinder[0] ?? [], ([anchor]) => {
                  const nearestRanges = rangesByFinder.map((places) => places.reduce((held, place) => (Math.abs(place[0] - anchor) < Math.abs(held[0] - anchor) ? place : held)));
                  const between = Number.sumAll(Array.window(Array.sort(nearestRanges, RANGE_ORDER), 2).map(([[, end], [start]]) => Math.max(0, start - end - 1)));
                  return text.field.weight * (together + Math.max(0, near + between * gap) + sequence);
              })
            : MISSED;
    }

    // --- [KINDS]

    readonly #joined: Kind = (needle) => {
        const letters = [...needle.replaceAll(/[\p{P}\p{Z}]+/gv, '')];
        const [first = '', ...rest] = letters.map(RegExp.escape);
        const pattern = Number.between(letters.length, { ...this.#typos, minimum: 2 }) ? new globalThis.RegExp(`${first}(?<![\\p{L}\\p{Nd}]${first})${rest.map((letter) => String.String.raw`[\p{P}\p{Z}]*${letter}`).join('')}`, 'gv') : undefined;
        return { within: ({ lower }) => pattern !== undefined && lower.search(pattern) !== -1, locate: ({ lower }) => (pattern === undefined ? [] : Array.fromIterable(lower.matchAll(pattern)).map(({ index, 0: { length } }) => [index, index + length] as const)) };
    };

    readonly #misspelled: Kind = (needle, rows) => {
        const words = Array.dedupe(Array.filter(this.#fuzzy.split(needle.replaceAll('"', ' ')), Predicate.isNotUndefined)).map((word) => ({ word, bends: Number.between(word.length, this.#typos) }));
        const texts = words.length > 1 || words.some(Struct.get('bends')) ? rows.flatMap((row) => row.texts.filter(({ field }) => field.typos)) : [];
        const written = words.map(({ word, bends }) => (bends ? word : `"${word}"`));
        const haystack = texts.map(({ lower }) => lower);
        const candidates = Array.reduce(written, Array.fromIterable(haystack.keys()), (held, word) => (held.length === 0 ? held : (this.#fuzzy.filter(haystack, word, held) ?? [])));
        const located = candidates.length === 0 ? [] : written.map((word) => this.#fuzzy.info(candidates, haystack, word).ranges);
        const found = new Map(candidates.map((at, order) => [texts[at], located.flatMap((ranges) => Array.chunksOf(ranges[order] ?? [], 2)).map(([start, end = start]): Range => [start, end])] as const));
        return { within: () => found.size > 0, locate: (text) => found.get(text) ?? [] };
    };

    readonly #abbreviated: Kind = (needle) => {
        const letters = /^[\p{L}\p{Nd}]{2,}$/v.test(needle) ? [...needle] : [];
        const within = ({ lower }: { readonly lower: string }) => letters.length > 0 && letters.reduce((from, letter) => afterNext(lower, letter, from), 0) !== UNFOUND;
        return {
            within,
            locate: (text) => {
                const opens = (starts: readonly number[]) => starts.findIndex((_, from) => letters.every((letter, at) => text.lower.startsWith(letter, starts[from + at] ?? text.lower.length)));
                const [run = []] = text.field.initials && within(text) ? this.#initials(text).flatMap((starts) => [opens(starts)].filter((from) => from !== -1).map((from) => starts.slice(from, from + letters.length))) : [];
                return run.map((start, at) => [start, start + (letters[at] ?? '').length] as const);
            },
        };
    };

    readonly #initials = Function.memoize(({ folded, source }: FieldText) => this.#words(source).map((words) => words.map(({ index }) => (folded === source ? index : this.#unify(source.slice(0, index)).length))));

    // --- [LETTERS]

    readonly #cased = (text: string) => (this.#ignores.case ? text.toLowerCase().replaceAll('ς', 'σ') : text);

    readonly #letter = (letter: string): string => {
        const lower = letter.toLowerCase();
        const known = this.#letters.get(lower) ?? Array.fromIterable(this.#letters.values()).find((held) => this.#equals(held, lower)) ?? lower;
        this.#letters.set(lower, known);
        return letter === lower ? known : known.toUpperCase();
    };

    #unify(text: string): string {
        return /^\p{ASCII}*$/v.test(text) ? text : Digits.fold(text.normalize('NFKD').replaceAll(this.#ignores.marks ? /[\p{Cf}\p{M}]/gv : /\p{Cf}/gv, '')).replaceAll(/[\p{L}--[\p{ASCII}\p{sc=Han}]]/gv, this.#letter);
    }

    #toSource({ folded, source }: FieldText, ranges: readonly Range[]): readonly Range[] {
        const clusters =
            folded === source || ranges.length === 0
                ? []
                : Array.fromIterable(this.#graphemes.segment(source)).flatMap(({ index, segment }) =>
                      this.#unify(segment)
                          .split('')
                          .map(() => [index, index + segment.length] as const),
                  );
        return clusters.length === 0 ? ranges : ranges.flatMap(([from, to]) => Array.match(clusters.slice(from, to), { onEmpty: Array.empty<Range>, onNonEmpty: (covered) => [[Array.headNonEmpty(covered)[0], Array.lastNonEmpty(covered)[1]] as const] }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const RANGE_ORDER = Order.Tuple([Number.Order, Number.Order]);

const best = <A>(values: readonly A[], rate: (value: A) => number): number => values.reduce((top, value) => Math.max(top, rate(value)), MISSED);

const placesOf = (text: string, needle: string): readonly Range[] => Array.unfold(needle === '' ? -1 : text.indexOf(needle), (at) => (at === -1 ? Option.none() : Option.some([[at, at + needle.length] as const, text.indexOf(needle, at + needle.length)] as const)));

const exact = (needle: string): ReturnType<Kind> => ({ within: ({ lower }) => lower.includes(needle), locate: ({ lower }) => placesOf(lower, needle) });

const breakAt = (text: string, at: number) => {
    const pair = text.slice(Math.max(0, at - 1), at + 1);
    return WITHIN_WORD.test(pair) ? Number.Number(SHAPE_CHANGE.test(pair)) : 2;
};

const inOrder = (text: FieldText, found: readonly Locate[]) => found.reduce((at, locate) => locate(text).find(([start]) => start >= at)?.[1] ?? UNFOUND, 0) !== UNFOUND;

const afterNext = (text: string, letter: string, from: number) => {
    const at = text.indexOf(letter, from);
    return at === -1 ? UNFOUND : at + letter.length;
};

const mergeRanges = (ranges: readonly Range[]): readonly Range[] => {
    const sorted = Array.sort(
        ranges.filter(([start, end]) => start < end),
        RANGE_ORDER,
    );
    const reached = Array.scan(sorted, MISSED, (top, [, end]) => Math.max(top, end));
    const accepted = sorted.flatMap(([start], at) => (start > (reached[at] ?? MISSED) ? [at] : []));
    return accepted.map((at, order) => [sorted[at]?.[0] ?? 0, reached[accepted[order + 1] ?? sorted.length] ?? 0]);
};

const ofKeyboard = (text: string) => text.normalize('NFKD').replaceAll(/\p{sc=Arabic}/gv, (letter) => KEYBOARD_FORMS[letter] ?? letter);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchMatcher };
