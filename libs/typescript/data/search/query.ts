import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Data, Equivalence, Function, Number, Option, Order, type Predicate, Record, String, Struct, UndefinedOr } from 'effect';
import { Grammar } from '#/grammar';

// --- [TYPES] ---------------------------------------------------------------------------

interface IndexField<A> extends Struct.Lambda {
    <V extends string | readonly string[]>(spec: { readonly value: (item: A) => V; readonly weight: number }): ReturnType<typeof indexField<A, V>>;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly value: (item: A) => infer V extends string | readonly string[] } ? ReturnType<typeof indexField<A, V>> : never;
}

interface ResolveSpans<A> extends Struct.Lambda {
    <V extends string | readonly string[]>(field: ReturnType<typeof indexField<A, V>>): V extends readonly string[] ? readonly (readonly (readonly [start: number, end: number])[])[] : readonly (readonly [start: number, end: number])[];
    readonly '~lambda.out': this['~lambda.in'] extends ReturnType<typeof indexField<A, infer V extends string | readonly string[]>> ? (V extends readonly string[] ? readonly (readonly (readonly [start: number, end: number])[])[] : readonly (readonly [start: number, end: number])[]) : never;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORD_CHAR = /[\p{L}\p{Nd}]/u;
const COMBINING_MARKS = /\p{M}/gu;
const LEADING_DASHES = /(?<=^|\s)-+/gu;
const SPAN_ORDER = Order.Tuple([Number.Order, Number.Order]);
const SCORES = {
    base: 10,
    substringBase: 24,
    exact: 20,
    prefix: 12,
    wholeTerm: 8,
    leftBoundary: 6,
    leftSubBoundary: 3,
    rightBoundary: 4,
    rightSubBoundary: 2,
    contiguous: 6,
    maxIntraPenalty: 5,
    proximityBase: 10,
    proximityCeiling: 16,
    proximityStep: 2,
    inOrder: 4,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{ readonly locales?: Intl.LocalesArgument; readonly sensitivity?: Intl.CollatorOptions['sensitivity']; readonly outOfOrder?: number }> {
    // --- [FIELDS]

    static readonly default = new Query({});
    static readonly #intl = Function.memoize(({ locales, sensitivity = 'base' }: Query) => {
        const collator = new Intl.Collator(locales, { usage: 'search', sensitivity, ignorePunctuation: true });
        return {
            equivalence: Equivalence.make<string>((left, right) => collator.compare(left, right) === 0),
            words: new Intl.Segmenter(locales, { granularity: 'word' }),
            graphemes: new Intl.Segmenter(locales, { granularity: 'grapheme' }),
            fuzzy: new UFuzzy({
                intraMode: 1,
                unicode: true,
                interSplit: String.String.raw`[^\p{L}\p{Nd}']+`,
                interBound: String.String.raw`[^\p{L}\p{Nd}]`,
                intraSplit: String.String.raw`\p{Ll}\p{Lu}`,
                intraBound: String.String.raw`\p{L}\p{Nd}|\p{Nd}\p{L}|\p{Ll}\p{Lu}`,
                intraChars: String.String.raw`[\p{L}\p{Nd}']`,
                toLower: (text) => text.toLowerCase(),
                compare: new Intl.Collator(locales, { usage: 'sort', sensitivity, numeric: true }).compare,
            }),
        };
    });

    // --- [OPERATIONS]

    static readonly segments = (text: string, ranges: readonly (readonly [start: number, end: number])[]): readonly { readonly text: string; readonly matched: boolean }[] => {
        const bounds = { minimum: 0, maximum: text.length };
        const merged = String.isEmpty(text) ? [] : mergeRanges(ranges.map(([start, end]) => [Number.clamp(start, bounds), Number.clamp(end, bounds)] as const).filter(([from, to]) => from < to));
        const [last, parts] = Array.mapAccum(merged, 0, (cursor, [start, end]) => [end, [...(cursor < start ? [{ text: text.slice(cursor, start), matched: false }] : []), { text: text.slice(start, end), matched: true }]] as const);
        return [...parts.flat(), ...(last < text.length ? [{ text: text.slice(last), matched: false }] : [])];
    };

    get equivalence() {
        return Query.#intl(this).equivalence;
    }

    #words(text: string): readonly string[] {
        return [...Query.#intl(this).words.segment(text)].filter(({ isWordLike }) => isWordLike === true).map(({ segment }) => segment);
    }

    containsWords(phrase: string): Predicate.Predicate<string> {
        const wanted = this.#words(phrase);
        return (text) => Array.isReadonlyArrayNonEmpty(wanted) && (this.equivalence(text, phrase) || Array.containsWith(Equivalence.Array(this.equivalence))(Array.window(this.#words(text), wanted.length), wanted));
    }

    index<A>(candidates: readonly A[], names: (candidate: A) => readonly string[]) {
        const { fuzzy, graphemes } = Query.#intl(this);
        const primary = candidates.map(names);
        const entries = candidates.flatMap((item, owner) => Array.getUnsafe(primary, owner).map((name) => ({ owner, item, name })));
        const haystack = entries.map(({ name }) => fold(name));
        const outOfOrder = this.outOfOrder ?? 3;
        const found = (query: string) => {
            const needle = stripDashes(query);
            const permuted = fuzzySearch(fuzzy, haystack, { needle, outOfOrder });
            const active = outOfOrder > 0 && Array.isReadonlyArrayEmpty(permuted.ranked) && Array.isReadonlyArrayNonEmpty(permuted.filtered) ? fuzzySearch(fuzzy, haystack, { needle, outOfOrder: 0 }) : permuted;
            const hits = [...active.ranked.map(({ index, ranges }) => ({ ...Array.getUnsafe(entries, index), ranges })), ...permuted.filtered.map((hit) => ({ ...Array.getUnsafe(entries, hit), ranges: Array.empty<number>() }))];
            return [...Map.groupBy(hits, ({ owner }) => owner).values()].flatMap(Array.take(1));
        };
        return {
            rank: (query: string): readonly A[] => (String.isEmpty(query.trim()) ? candidates : found(query).map(({ item }) => item)),
            matches: (query: string) =>
                String.isEmpty(query.trim())
                    ? candidates.map((item, owner) => ({ item, name: Array.getUnsafe(primary, owner)[0] ?? '', ranges: Array.empty<readonly [start: number, end: number]>() }))
                    : found(query).map(({ item, name, ranges }) => ({ item, name, ranges: mergeRanges(mapRanges(graphemes, name, ranges)) })),
        };
    }

    fields<A, const Fields extends Record<string, { readonly value: (item: A) => string | readonly string[]; readonly weight: number }>, S extends string = never, F extends string = never, G extends string = never>(
        candidates: readonly A[],
        options: {
            readonly fields: Fields;
            readonly prior?: ((item: A, index: number) => number) | undefined;
            readonly grammar?: Grammar<S, F, G> | undefined;
            readonly matchesScope?: ((item: A, scope: S) => boolean) | undefined;
            readonly matchesFilter?: ((item: A, filter: { readonly key: F | G; readonly value: string; readonly negated: boolean }) => boolean) | undefined;
        },
    ) {
        const { fuzzy, graphemes } = Query.#intl(this);
        const indexedRecord = Struct.map(
            options.fields,
            Struct.lambda<IndexField<A>>((spec) => indexField(candidates, spec)),
        );
        const indexed: readonly ReturnType<typeof indexField<A, string | readonly string[]>>[] = Record.values(indexedRecord);
        const fieldByKey = new Map<string, ReturnType<typeof indexField<A, string | readonly string[]>>>(Record.toEntries(indexedRecord));
        const priors = candidates.map((item, index) => options.prior?.(item, index) ?? 0);
        const ownerOrder = Order.combineAll<{ readonly owner: number; readonly score: number }>([Order.mapInput(Order.flip(Number.Order), ({ score }) => score), Order.mapInput(Order.flip(Number.Order), ({ owner }) => Array.getUnsafe(priors, owner)), Order.mapInput(Number.Order, ({ owner }) => owner)]);
        const outOfOrder = this.outOfOrder ?? 3;
        const modes = outOfOrder > 0 ? ([0, outOfOrder] as const) : ([0] as const);
        const allOwners = Array.match(candidates, { onEmpty: Array.empty<number>, onNonEmpty: (list) => Array.makeBy(list.length, Function.identity) });

        const evaluate = (query: string) => {
            const parsed = (options.grammar ?? Grammar.empty).parse(query);
            return Array.match(parsed.sourceSpans, {
                onEmpty: () =>
                    Array.sort(
                        allOwners.map((owner) => ({ owner, score: 0, hits: Array.empty<{ readonly field: (typeof indexed)[number]; readonly element: number; readonly text: string; readonly ranges: readonly number[] }>() })),
                        ownerOrder,
                    ),
                onNonEmpty: () => {
                    const foldedFilters = parsed.filters.map((filter) => ({ filter, folded: foldLower(filter.value) }));
                    const negatedTerms = Array.filter(parsed.negated.map(foldLower), String.isNonEmpty);
                    const initial = allOwners
                        .filter((owner) => {
                            const item = Array.getUnsafe(candidates, owner);
                            return (
                                parsed.scopes.every((scope) => options.matchesScope?.(item, scope) ?? true) &&
                                foldedFilters.every(({ filter, folded }) =>
                                    UndefinedOr.match(options.matchesFilter, {
                                        onDefined: (matches) => matches(item, filter),
                                        onUndefined: () => UndefinedOr.match(fieldByKey.get(filter.key), { onUndefined: Function.constTrue, onDefined: (field) => (String.isNonEmpty(folded) && hasText(field, owner, folded)) !== filter.negated }),
                                    }),
                                ) &&
                                negatedTerms.every((term) => indexed.every((field) => !hasText(field, owner, term)))
                            );
                        })
                        .map((owner) => ({
                            owner,
                            score: 0,
                            hits: foldedFilters
                                .filter(({ filter, folded }) => !filter.negated && String.isNonEmpty(folded))
                                .flatMap(({ filter, folded }) =>
                                    Array.fromNullishOr(fieldByKey.get(filter.key)).flatMap((field) => (field.byOwner.get(owner) ?? []).flatMap((entry) => Array.match(substringRanges(entry.lower, folded), { onEmpty: Array.empty, onNonEmpty: (ranges) => [{ field, element: entry.element, text: entry.text, ranges }] }))),
                                ),
                        }));

                    const afterPhrases = narrow(initial, Array.filter(parsed.phrases.map(foldLower), String.isNonEmpty), (phrase, surviving) => indexed.flatMap((field) => matchSubstring(field, phrase, surviving)));
                    const terms = Array.filter(parsed.terms.map(stripDashes), String.isNonEmpty);
                    const afterTerms = narrow(afterPhrases, terms, (needle, surviving) => {
                        const split = fuzzy.split(needle);
                        return indexed.flatMap((field) =>
                            Array.match(split, {
                                onEmpty: () => matchSubstring(field, needle.toLowerCase(), surviving),
                                onNonEmpty: () =>
                                    fuzzySearch(fuzzy, field.haystack, { needle, outOfOrder: 0 }).hits.flatMap(({ index, ranges, score }) => {
                                        const entry = Array.getUnsafe(field.entries, index);
                                        return surviving.has(entry.owner) ? [{ owner: entry.owner, score: field.weight * score, hit: { field, element: entry.element, text: entry.text, ranges } }] : [];
                                    }),
                            }),
                        );
                    });

                    const bonusByOwner = Option.liftPredicate(terms.join(' '), (joined) => terms.length >= 2 && Array.isReadonlyArrayNonEmpty(afterTerms) && fuzzy.split(joined).length >= 2).pipe(
                        Option.map((joined) => {
                            const surviving = new Set(afterTerms.map(({ owner }) => owner));
                            return Map.groupBy(
                                indexed.flatMap((field) => {
                                    const activeEntries = field.entries.filter(({ owner }) => surviving.has(owner));
                                    const activeHaystack = activeEntries.map(Struct.get('folded'));
                                    return modes.flatMap((mode) =>
                                        fuzzySearch(fuzzy, activeHaystack, { needle: joined, outOfOrder: mode }).ranked.map(({ index, interIns }) => ({
                                            owner: Array.getUnsafe(activeEntries, index).owner,
                                            bonus: field.weight * (SCORES.proximityBase + Number.max(0, SCORES.proximityCeiling - Number.max(0, interIns - (terms.length - 1)) * SCORES.proximityStep) + (mode === 0 ? SCORES.inOrder : 0)),
                                        })),
                                    );
                                }),
                                Struct.get('owner'),
                            );
                        }),
                        Option.getOrElse(() => new Map<number, readonly { readonly owner: number; readonly bonus: number }[]>()),
                    );

                    return Array.sort(
                        afterTerms.map((state) => ({
                            ...state,
                            score: state.score + maxOrZero(Array.map(bonusByOwner.get(state.owner) ?? [], Struct.get('bonus'))),
                        })),
                        ownerOrder,
                    );
                },
            });
        };

        return {
            rank: (query: string): readonly A[] => evaluate(query).map(({ owner }) => Array.getUnsafe(candidates, owner)),
            matches: (query: string) =>
                evaluate(query).map(({ owner, score, hits }) => {
                    const byField = Map.groupBy(hits, ({ field }) => field);
                    const resolve = (fieldHits: readonly { readonly text: string; readonly ranges: readonly number[] }[]) => mergeRanges(fieldHits.flatMap(({ text, ranges }) => mapRanges(graphemes, text, ranges)));
                    const spans = Struct.map(
                        indexedRecord,
                        Struct.lambda<ResolveSpans<A>>((field) => {
                            const fieldHits = byField.get(field) ?? [];
                            return UndefinedOr.match(field.counts[owner], {
                                onUndefined: () => resolve(fieldHits),
                                onDefined: (count) => {
                                    const byElement = Map.groupBy(fieldHits, ({ element }) => element);
                                    return count === 0 ? [] : Array.makeBy(count, (element) => resolve(byElement.get(element) ?? []));
                                },
                            });
                        }),
                    );
                    return { item: Array.getUnsafe(candidates, owner), score, spans };
                }),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexField = <A, V extends string | readonly string[]>(candidates: readonly A[], { value, weight }: { readonly value: (item: A) => V; readonly weight: number }) => {
    const extracted = candidates.map(value);
    const entries = extracted.flatMap((raw, owner) =>
        Array.ensure(raw).map((text, element) => {
            const folded = fold(text);
            return { owner, element, text, folded, lower: folded.toLowerCase() };
        }),
    );
    return { value, weight, entries, haystack: entries.map(({ folded }) => folded), byOwner: Map.groupBy(entries, ({ owner }) => owner), counts: extracted.map((raw) => (Array.isArray(raw) ? raw.length : undefined)) };
};

const maxOrZero = (values: readonly number[]): number =>
    Array.match(values, {
        onEmpty: () => 0,
        onNonEmpty: (items) => Number.ReducerMax.combineAll(items),
    });

const fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(COMBINING_MARKS, ''));

const foldLower = (text: string): string => fold(text).toLowerCase();

const stripDashes = (text: string): string => fold(text).replaceAll(LEADING_DASHES, '');

const hasText = (field: { readonly byOwner: ReadonlyMap<number, readonly { readonly lower: string }[]> }, owner: number, needle: string): boolean => (field.byOwner.get(owner) ?? []).some(({ lower }) => lower.includes(needle));

const mergeRanges = (spans: readonly (readonly [start: number, end: number])[]): readonly (readonly [start: number, end: number])[] =>
    Array.reduce(Array.sort(spans, SPAN_ORDER), Array.empty<readonly [start: number, end: number]>(), (merged, [start, end]) =>
        Array.matchRight(merged, { onEmpty: () => [[start, end] as const], onNonEmpty: (before, [first, last]) => (start <= last ? [...before, [first, Number.max(last, end)] as const] : [...merged, [start, end] as const]) }),
    );

const mapRanges = (graphemes: Intl.Segmenter, text: string, ranges: readonly number[]): readonly (readonly [start: number, end: number])[] => {
    const units = [...graphemes.segment(text)].flatMap((cluster) =>
        fold(cluster.segment)
            .split('')
            .map(() => cluster),
    );
    return Array.chunksOf(ranges, 2).flatMap(([from, to = 0]) =>
        Array.get(units, from).pipe(
            Option.zipWith(Array.get(units, to - 1), (first, last) => [first.index, last.index + last.segment.length] as const),
            Option.toArray,
        ),
    );
};

const substringRanges = (haystack: string, needle: string): readonly number[] => (String.isEmpty(needle) ? [] : Array.unfold(0, (cursor) => Option.liftPredicate(haystack.indexOf(needle, cursor), (at) => at !== -1).pipe(Option.map((at) => [[at, at + needle.length] as const, at + needle.length] as const))).flat());

const fuzzySearch = (fuzzy: UFuzzy, haystack: string[], { needle, outOfOrder }: { readonly needle: string; readonly outOfOrder: number }) =>
    Array.match(haystack, {
        onEmpty: () => ({
            filtered: Array.empty<number>(),
            ranked: Array.empty<{ readonly index: number; readonly ranges: readonly number[]; readonly score: number; readonly interIns: number }>(),
            hits: Array.empty<{ readonly index: number; readonly ranges: readonly number[]; readonly score: number; readonly interIns: number }>(),
        }),
        onNonEmpty: () => {
            const [rawFiltered, info, order] = fuzzy.search(haystack, needle, outOfOrder, Number.Number.POSITIVE_INFINITY);
            const filtered = rawFiltered ?? Array.empty<number>();
            const ranked =
                info === null
                    ? []
                    : order.map((position) => {
                          const index = Array.getUnsafe(info.idx, position);
                          const intra = Array.getUnsafe(info.intraIns, position);
                          const score =
                              SCORES.base +
                              (Array.getUnsafe(haystack, index).length === needle.length && intra === 0 ? SCORES.exact : 0) +
                              (Array.getUnsafe(info.start, position) === 0 && intra === 0 ? SCORES.prefix : 0) +
                              (Array.getUnsafe(info.terms, position) > 0 ? SCORES.wholeTerm : 0) +
                              Number.max(Array.getUnsafe(info.interLft2, position) > 0 ? SCORES.leftBoundary : 0, Array.getUnsafe(info.interLft1, position) > 0 ? SCORES.leftSubBoundary : 0) +
                              Number.max(Array.getUnsafe(info.interRgt2, position) > 0 ? SCORES.rightBoundary : 0, Array.getUnsafe(info.interRgt1, position) > 0 ? SCORES.rightSubBoundary : 0) +
                              (intra === 0 ? SCORES.contiguous : -Number.min(SCORES.maxIntraPenalty, intra));
                          return { index, ranges: Array.getUnsafe(info.ranges, position), score, interIns: Array.getUnsafe(info.interIns, position) };
                      });
            return { filtered, ranked, hits: info === null ? filtered.map((index) => ({ index, ranges: Array.empty<number>(), score: SCORES.base, interIns: 0 })) : ranked };
        },
    });

const narrow = <H, T>(states: readonly { readonly owner: number; readonly score: number; readonly hits: readonly H[] }[], inputs: readonly T[], match: (input: T, surviving: ReadonlySet<number>) => readonly { readonly owner: number; readonly score: number; readonly hit: H }[]) =>
    Array.reduce(inputs, states, (alive, input) =>
        Array.match(alive, {
            onEmpty: Array.empty,
            onNonEmpty: (current) => {
                const byOwner = Map.groupBy(match(input, new Set(current.map(({ owner }) => owner))), ({ owner }) => owner);
                return current.flatMap((state) =>
                    UndefinedOr.match(byOwner.get(state.owner), {
                        onUndefined: Array.empty,
                        onDefined: (matched) => [{ owner: state.owner, score: state.score + maxOrZero(Array.map(matched, Struct.get('score'))), hits: [...state.hits, ...Array.map(matched, Struct.get('hit'))] }],
                    }),
                );
            },
        }),
    );

const matchSubstring = <F extends { readonly weight: number; readonly entries: readonly { readonly owner: number; readonly element: number; readonly text: string; readonly lower: string }[] }>(field: F, lowerNeedle: string, surviving: ReadonlySet<number>) =>
    field.entries
        .filter(({ owner }) => surviving.has(owner))
        .flatMap((entry) => {
            const ranges = substringRanges(entry.lower, lowerNeedle);
            return Array.matchLeft(ranges, {
                onEmpty: Array.empty,
                onNonEmpty: (firstStart) => {
                    const end = firstStart + lowerNeedle.length;
                    const leftBound = firstStart === 0 || !WORD_CHAR.test(entry.lower[firstStart - 1] ?? '');
                    const rightBound = end === entry.lower.length || !WORD_CHAR.test(entry.lower[end] ?? '');
                    return [
                        {
                            owner: entry.owner,
                            score: field.weight * (SCORES.substringBase + (entry.lower === lowerNeedle ? SCORES.exact : 0) + (firstStart === 0 ? SCORES.prefix : 0) + (leftBound ? SCORES.leftBoundary : 0) + (rightBound ? SCORES.rightBoundary : 0)),
                            hit: { field, element: entry.element, text: entry.text, ranges },
                        },
                    ];
                },
            });
        });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
