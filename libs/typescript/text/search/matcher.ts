import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Chunk, Data, Equivalence, Function, Iterable, MutableRef, Number, Option, Order, Predicate, Record, RegExp, Result, String, UndefinedOr } from 'effect';
import { Grammar } from '#/grammar';

// --- [VALUES] --------------------------------------------------------------------------

const SCORES = { match: 16, exact: 20, prefix: 12, word: 8, left: 6, right: 4, together: 10, near: 16, gap: -2, ordered: 4 } as const;
const UNPARSED = Grammar.empty.parse('');
const LONGEST_WORD = 32;
const MISSED = Number.Number.NEGATIVE_INFINITY;
const WORD_CHARS = String.String.raw`[\p{L}\p{Nd}]`;
const WORD_SHAPE = String.String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`;
const RANGE_ORDER = Order.Tuple([Number.Order, Number.Order]);
const INSIDE_WORD = [WORD_CHARS, `(?!${WORD_SHAPE})${WORD_CHARS}`].map((start) => new globalThis.RegExp(`^${start}${WORD_CHARS}$`, 'v'));

// --- [TYPES] ---------------------------------------------------------------------------

type Range = readonly [start: number, end: number];

interface Text {
    readonly field: string;
    readonly position: number;
    readonly weight: number;
    readonly initials: boolean;
    readonly source: string;
    readonly folded: string;
    readonly lower: string;
}

interface Finder {
    readonly tier: number;
    readonly within: Predicate.Predicate<string>;
    readonly score: (text: Text) => number;
    readonly places: (text: Text) => readonly Range[];
    readonly ranges: (text: Text) => readonly Range[];
}

interface State<out A> {
    readonly row: { readonly item: A; readonly position: number; readonly prior: number; readonly texts: readonly Text[]; readonly joined: string };
    readonly score: number;
    readonly tier: number;
    readonly finders: readonly Finder[];
}

type Ranked<A, Field extends string> = { readonly item: A; readonly score: number; readonly ranges: (field: Field, position?: number) => readonly Range[] };

class SearchMatcher extends Data.Class<{ readonly locales?: Intl.LocalesArgument; readonly sensitivity?: Intl.CollatorOptions['sensitivity']; readonly scores?: { readonly [K in keyof typeof SCORES]?: number } }> {
    static readonly default = new SearchMatcher({});
    static readonly segments = (text: string, ranges: Iterable<Range>): readonly { readonly text: string; readonly matched: boolean }[] => {
        const bounds = { minimum: 0, maximum: text.length };
        const cuts = mergeRanges(
            Iterable.filter(
                Iterable.map(ranges, ([start, end]) => [Number.clamp(start, bounds), Number.clamp(end, bounds)] as const),
                ([from, to]) => from < to,
            ),
        ).flat();
        return Array.window([0, ...cuts, text.length], 2).flatMap(([start, end], index) => (start < end ? [{ text: text.slice(start, end), matched: index % 2 === 1 }] : []));
    };

    readonly #scores = { ...SCORES, ...this.scores };
    readonly #collator = new Intl.Collator(this.locales, { usage: 'search', sensitivity: this.sensitivity ?? 'base', ignorePunctuation: true });
    readonly #graphemes = new Intl.Segmenter(this.locales, { granularity: 'grapheme' });
    readonly #segmenter = new Intl.Segmenter(this.locales, { granularity: 'word' });
    readonly #fuzzy = new UFuzzy({ intraMode: 1, unicode: true, interSplit: String.String.raw`[^\p{L}\p{Nd}']+`, interBound: String.String.raw`[^\p{L}\p{Nd}]`, intraSplit: String.String.raw`\p{Ll}\p{Lu}`, intraBound: WORD_SHAPE, intraChars: String.String.raw`[\p{L}\p{Nd}']`, toLower: String.toLowerCase });

    get equivalence() {
        return Equivalence.make<string>((left, right) => this.#collator.compare(left, right) === 0);
    }

    containsWords(phrase: string): Predicate.Predicate<string> {
        const { equivalence } = this;
        const contains = Array.containsWith(Equivalence.Array(Equivalence.mapInput(equivalence, ({ segment }: Intl.SegmentData) => segment)));
        return Array.match(this.#words(phrase), { onEmpty: () => Function.constFalse, onNonEmpty: (wanted) => (text: string) => equivalence(text, phrase) || contains(Array.window(this.#words(text), wanted.length), wanted) });
    }

    rank<A, const Field extends string, S extends string = never, G extends string = never>({
        fields,
        grammar: stated,
        prior = Function.constant(0),
    }: {
        readonly fields: Record.ReadonlyRecord<Field, { readonly value: (item: A) => string | readonly string[]; readonly weight?: number; readonly initials?: boolean; readonly aliases?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }>;
        readonly grammar?: Grammar<A, S, Field, G> | Omit<Exclude<ConstructorParameters<typeof Grammar<A, S, Field, G>>[0], undefined>, 'fields'>;
        readonly prior?: (item: A, position: number) => number;
    }): (items: readonly A[], query: string | ReturnType<Grammar<A, S, Field, G>['parse']>) => readonly Ranked<A, Field>[] {
        const grammar = stated === undefined || stated instanceof Grammar ? stated : new Grammar<A, S, Field, G>({ ...stated, fields });
        const read = (item: A) => {
            const texts = Record.toEntries(fields).flatMap(([field, { value, weight = 1, initials = true }]) => Array.ensure(value(item)).map((source, position): Text => ({ field, position, weight, initials, source, ...fold(source) })));
            return { texts, joined: texts.map(({ lower }) => lower).join('\n') };
        };
        const readOnce = Function.memoize((item: A & object) => read(item));
        const listOf = Function.memoize((items: readonly A[]) => ({
            rows: items.map((item, position) => ({ item, position, prior: prior(item, position), ...(Predicate.isObjectOrArray(item) ? readOnce(item) : read(item)) })),
            latest: MutableRef.make<{ readonly query: unknown; readonly ranked: readonly Ranked<A, Field>[] } | undefined>(undefined),
        }));
        const search = (rows: ReturnType<typeof listOf>['rows'], query: string | ReturnType<Grammar<A, S, Field, G>['parse']>): readonly Ranked<A, Field>[] => {
            const { filters, negated, phrases, scopes, terms } = Predicate.isString(query) ? (grammar?.parse(query) ?? { ...UNPARSED, terms: query.split(/\s+/v) }) : query;
            const unwanted = foldAll(negated);
            const sought = new Map(filters.map((filter) => [filter, this.#exact(fold(filter.value).lower)]));
            const named = new Set<string>(Record.keys(fields));
            const opening: readonly State<A>[] = rows
                .filter(({ item, joined, texts }) => (grammar?.accepts(item, { scopes, filters }, (filter) => (named.has(filter.key) ? texts.some(({ field, lower }) => field === filter.key && sought.get(filter)?.within(lower)) : undefined)) ?? true) && !unwanted.some((needle) => joined.includes(needle)))
                .map((row) => ({ row, score: 0, tier: 0, finders: [] }));
            return Array.reduce(foldAll(terms.map(String.replace(/^-+/v, ''))), Array.reduce(foldAll(phrases), opening, narrow([this.#exact])), narrow([this.#exact, this.#misspelled, this.#abbreviated]))
                .map((state) => (state.finders.length < 2 ? state : { ...state, score: state.score + Number.ReducerMax.combineAll([0, ...state.row.texts.flatMap((text) => this.#rateTogether(text, state.finders))]) }))
                .toSorted((left, right) => left.tier - right.tier || right.score - left.score || right.row.prior - left.row.prior || left.row.position - right.row.position)
                .map(({ finders, row: { item, texts }, score }) => ({
                    item,
                    score,
                    ranges: (field, position = 0) =>
                        mergeRanges(texts.filter((text) => text.field === field && text.position === position).flatMap((text) => [...finders, ...Array.fromIterable(sought).flatMap(([{ key, negated: excluded }, finder]) => (key === text.field && !excluded ? [finder] : []))].flatMap(({ ranges }) => ranges(text)))),
                }));
        };
        return (items, query) => {
            const { latest, rows } = listOf(items);
            const answered = MutableRef.get(latest);
            const ranked = answered?.query === query ? answered.ranked : search(rows, query);
            MutableRef.set(latest, { query, ranked });
            return ranked;
        };
    }

    readonly #exact = (needle: string): Finder => {
        const atWord = new globalThis.RegExp(`(?<!${WORD_CHARS})${RegExp.escape(needle)}`, 'v');
        const within = (text: string) => needle !== '' && text.includes(needle);
        const places = ({ lower }: Text): readonly Range[] =>
            needle === ''
                ? []
                : Array.unfold(0, (from) =>
                      Option.map(
                          Option.liftPredicate(lower.indexOf(needle, from), (at) => at !== -1),
                          (at) => [[at, at + needle.length] as const, at + needle.length] as const,
                      ),
                  );
        return {
            tier: 0,
            within,
            score: (text) => {
                const start = within(text.lower) ? Math.max(text.lower.indexOf(needle), text.lower.search(atWord)) : -1;
                return start === -1 ? MISSED : this.#rate(text, [start, start + needle.length]);
            },
            places,
            ranges: (text) => this.#toSource(text, places(text)),
        };
    };

    readonly #misspelled = (needle: string, texts: () => readonly Text[]): Finder => {
        const words = Array.filter(this.#fuzzy.split(needle.replaceAll('"', ' ')), Predicate.isNotUndefined);
        const searched = needle.length < 3 || words.length === 0 || words.some(({ length }) => length > LONGEST_WORD) ? [] : texts();
        const haystack = searched.map(({ folded }) => folded);
        const near = Array.reduce(words, Array.fromIterable(haystack.keys()), (held, word) => (held.length === 0 ? held : (this.#fuzzy.filter(haystack, word, held) ?? [])));
        const cuts = near.length === 0 ? [] : words.map((word) => this.#fuzzy.info(near, haystack, word).ranges);
        const found = new Map(near.map((at, order) => [Array.getUnsafe(searched, at), cuts.flatMap((ranges) => Array.chunksOf(ranges[order] ?? [], 2)).map(([start, end = start]): Range => [start, end])] as const));
        const span = (text: Text): readonly Range[] => UndefinedOr.match(found.get(text), { onUndefined: Array.empty, onDefined: (held) => [[Number.ReducerMin.combineAll(held.map(([start]) => start)), Number.ReducerMax.combineAll(held.map(([, end]) => end))]] });
        return { tier: 1, within: () => found.size > 0, score: (text) => span(text).map((place) => this.#rate(text, place))[0] ?? MISSED, places: span, ranges: (text) => this.#toSource(text, found.get(text) ?? []) };
    };

    readonly #abbreviated = (needle: string): Finder => {
        const letters = Array.fromIterable(needle);
        const within = (text: string) => letters.length > 1 && letters.reduce((from, letter) => (from === -1 || !text.includes(letter, from) ? -1 : text.indexOf(letter, from) + letter.length), 0) !== -1;
        const startsAt = (text: Text) => (text.initials && within(text.lower) ? this.#initialsOf(text).findIndex((_, at, initials) => letters.every((letter, offset) => initials[at + offset]?.letter === letter)) : -1);
        return {
            tier: 2,
            within,
            score: (text) => {
                const at = startsAt(text);
                return at === -1 ? MISSED : text.weight * (at === 0 ? this.#scores.prefix : this.#scores.left);
            },
            places: Array.empty,
            ranges: (text) =>
                Option.liftPredicate(startsAt(text), (at) => at !== -1).pipe(
                    Option.match({
                        onNone: Array.empty,
                        onSome: (at) =>
                            this.#initialsOf(text)
                                .slice(at, at + letters.length)
                                .map(({ range }) => range),
                    }),
                ),
        };
    };

    readonly #initialsOf = Function.memoize(({ source }: Text) =>
        this.#words(source).map(({ index, segment }) => {
            const { segment: first } = Iterable.headUnsafe(this.#graphemes.segment(segment));
            const [letter] = fold(first).lower;
            return { letter, range: [index, index + first.length] as const };
        }),
    );

    #words(text: string): readonly Intl.SegmentData[] {
        return Array.fromIterable(this.#segmenter.segment(text)).filter(({ isWordLike }) => isWordLike);
    }

    #rate({ folded, weight }: Text, [start, end]: Range): number {
        const { exact, left, match, prefix, right, word } = this.#scores;
        const before = boundary(folded, start);
        const after = boundary(folded, end);
        return weight * (match + before * left + after * right + (before * after > 0 ? word : 0) + (start === 0 ? prefix : 0) + (end - start === folded.length ? exact : 0));
    }

    #rateTogether(text: Text, finders: readonly Finder[]): readonly number[] {
        const { gap, near, ordered, together } = this.#scores;
        const placed = finders.map(({ places }) => places(text));
        return placed.every(Array.isReadonlyArrayNonEmpty)
            ? (placed[0] ?? []).map(([anchor]) => {
                  const chosen = placed.map(Array.min(Order.mapInput(Number.Order, ([start]: Range) => Math.abs(start - anchor))));
                  const between = Number.sumAll(Array.window(Array.sort(chosen, RANGE_ORDER), 2).map(([[, end], [start]]) => Math.max(0, start - end - 1)));
                  return text.weight * (together + Math.max(0, near + between * gap) + (Array.window(chosen, 2).every(([[, end], [start]]) => end <= start) ? ordered : 0));
              })
            : [];
    }

    #toSource({ folded, source }: Text, ranges: readonly Range[]): readonly Range[] {
        const clusters = folded === source || Array.isReadonlyArrayEmpty(ranges) ? [] : Array.fromIterable(this.#graphemes.segment(source)).flatMap(({ index, segment }) => Array.replicate([index, index + segment.length] as const, fold(segment).folded.length));
        return Array.isReadonlyArrayEmpty(clusters) ? ranges : ranges.flatMap(([from, to]) => Array.match(clusters.slice(from, to), { onEmpty: Array.empty<Range>, onNonEmpty: (covered) => [[Array.headNonEmpty(covered)[0], Array.lastNonEmpty(covered)[1]] as const] }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const fold = (text: string) => {
    const folded = /^\p{ASCII}*$/v.test(text) ? text : Digits.fold(text.normalize('NFKD').replaceAll(/\p{M}/gv, ''));
    return { folded, lower: folded.toLowerCase() };
};

const foldAll = (texts: readonly string[]) => Array.dedupe(texts.map((text) => fold(text).lower)).filter(String.isNonEmpty);

const narrow =
    (tiers: readonly ((needle: string, texts: () => readonly Text[]) => Finder)[]) =>
    <A>(states: readonly State<A>[], needle: string): readonly State<A>[] => {
        const [, found] = Array.mapAccum(tiers, states, (missed, tier) => {
            const finder = tier(needle, () => missed.flatMap(({ row }) => row.texts));
            const [met, rest] = Array.partition(missed, (state) => {
                const score = finder.within(state.row.joined) ? Number.ReducerMax.combineAll(state.row.texts.map(finder.score)) : MISSED;
                return score === MISSED ? Result.fail(state) : Result.succeed({ ...state, score: state.score + score, tier: state.tier + finder.tier, finders: [...state.finders, finder] });
            });
            return [rest, met] as const;
        });
        return found.flat();
    };

const boundary = (text: string, at: number) => INSIDE_WORD.filter((inside) => !inside.test(text.slice(Math.max(0, at - 1), at + 1))).length / INSIDE_WORD.length;

const mergeRanges = (ranges: Iterable<Range>): readonly Range[] =>
    Chunk.toReadonlyArray(
        Array.reduce(Array.sort(ranges, RANGE_ORDER), Chunk.empty<Range>(), (merged, [start, end]) =>
            Chunk.last(merged).pipe(
                Option.filter(([, last]) => start <= last),
                Option.match({ onNone: () => Chunk.append(merged, [start, end] as const), onSome: ([first, last]) => merged.pipe(Chunk.dropRight(1), Chunk.append([first, Math.max(last, end)] as const)) }),
            ),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchMatcher };
