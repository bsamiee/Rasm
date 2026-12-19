import UFuzzy from '@leeoniya/ufuzzy';
import { Digits } from '@rasm/format/digits';
import { Array, Chunk, Data, Equivalence, Function, Iterable, Number, Option, Order, Predicate, Record, Result, String, Struct, UndefinedOr } from 'effect';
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

const WORD_CHAR = /[\p{L}\p{Nd}]/v;
const COMBINING_MARKS = /\p{M}/gv;
const LEADING_DASHES = /(?<=^|\s)-+/gv;
const SPAN_ORDER = Order.Tuple([Number.Order, Number.Order]);
const SCORES = { base: 10, substringBase: 24, exact: 20, prefix: 12, wholeTerm: 8, leftBoundary: 6, leftSubBoundary: 3, rightBoundary: 4, rightSubBoundary: 2, contiguous: 6, maxIntraPenalty: 5, proximityBase: 10, proximityCeiling: 16, proximityStep: 2, inOrder: 4 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Query extends Data.Class<{ readonly locales?: Intl.LocalesArgument; readonly sensitivity?: Intl.CollatorOptions['sensitivity']; readonly outOfOrder?: number; readonly scores?: { readonly [K in keyof typeof SCORES]?: number } }> {
    // --- [FIELDS]

    static readonly default = new Query({});
    static readonly #engine = Function.memoize(({ locales, sensitivity = 'base', outOfOrder = 3, scores }: Query) => {
        const collator = new Intl.Collator(locales, { usage: 'search', sensitivity, ignorePunctuation: true });
        return {
            outOfOrder,
            scores: { ...SCORES, ...scores },
            modes: Array.dedupe([0, Number.max(0, outOfOrder)]),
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
        const cuts = mergeRanges(
            Iterable.filter(
                Iterable.map(ranges, ([start, end]) => [Number.clamp(start, bounds), Number.clamp(end, bounds)] as const),
                ([from, to]) => from < to,
            ),
        ).flat();
        return Array.window([0, ...cuts, text.length], 2).flatMap(([start, end], index) => (start < end ? [{ text: text.slice(start, end), matched: index % 2 === 1 }] : []));
    };

    get equivalence() {
        return Query.#engine(this).equivalence;
    }

    #words(text: string): readonly string[] {
        return Array.filterMap(Query.#engine(this).words.segment(text), ({ isWordLike, segment }) => (isWordLike === true ? Result.succeed(segment) : Result.failVoid));
    }

    containsWords(phrase: string): Predicate.Predicate<string> {
        const contains = Array.containsWith(Equivalence.Array(this.equivalence));
        return Array.match(this.#words(phrase), { onEmpty: () => Function.constFalse, onNonEmpty: (wanted) => (text: string) => this.equivalence(text, phrase) || contains(Array.window(this.#words(text), wanted.length), wanted) });
    }

    index<A>(candidates: readonly A[], names: (candidate: A) => readonly string[]) {
        const { fuzzy, graphemes, outOfOrder } = Query.#engine(this);
        const primary = candidates.map(names);
        const entries = primary.flatMap((labels, owner) => {
            const item = Array.getUnsafe(candidates, owner);
            return labels.map((name) => ({ owner, item, name }));
        });
        const haystack = entries.map(({ name }) => fold(name));
        const found = (query: string) => {
            const needle = stripDashes(query);
            const searched = fuzzy.search(haystack, needle, outOfOrder, Number.Number.POSITIVE_INFINITY);
            const [filtered, , order] = searched;
            const [, ranked, positions] = outOfOrder > 0 && (order?.length ?? 0) === 0 && filtered !== null && Array.isReadonlyArrayNonEmpty(filtered) ? fuzzy.search(haystack, needle, 0, Number.Number.POSITIVE_INFINITY) : searched;
            const hits = [
                ...(ranked === null ? [] : positions.map((position) => ({ entry: Array.getUnsafe(entries, Array.getUnsafe(ranked.idx, position)), ranges: Array.getUnsafe(ranked.ranges, position) }))),
                ...(filtered ?? []).map((index) => ({ entry: Array.getUnsafe(entries, index), ranges: Array.empty<number>() })),
            ];
            return Iterable.map(Map.groupBy(hits, ({ entry }) => entry.owner).values(), (owned) => Array.getUnsafe(owned, 0));
        };
        return {
            rank: (query: string): readonly A[] => (String.hasNonWhitespace(query) ? Array.fromIterable(Iterable.map(found(query), ({ entry }) => entry.item)) : candidates),
            matches: (query: string) =>
                String.hasNonWhitespace(query)
                    ? Array.fromIterable(Iterable.map(found(query), ({ entry: { item, name }, ranges }) => ({ item, name: Option.some(name), ranges: mergeRanges(projectRanges(graphemes, name, ranges)) })))
                    : candidates.map((item, owner) => ({ item, name: Array.head(Array.getUnsafe(primary, owner)), ranges: Array.empty<readonly [start: number, end: number]>() })),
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
        const { fuzzy, graphemes, modes, scores } = Query.#engine(this);
        const indexedRecord = Struct.map(
            options.fields,
            Struct.lambda<IndexField<A>>((spec) => indexField(candidates, spec)),
        );
        const fieldByKey: Record.ReadonlyRecord<string, ReturnType<typeof indexField<A, string | readonly string[]>>> = indexedRecord;
        const indexed = Record.values(fieldByKey);
        const priors = candidates.map((item, index) => options.prior?.(item, index) ?? 0);
        const ownerOrder = Order.combineAll<{ readonly owner: number; readonly score: number }>([Order.mapInput(Order.flip(Number.Order), ({ score }) => score), Order.mapInput(Order.flip(Number.Order), ({ owner }) => Array.getUnsafe(priors, owner)), Order.mapInput(Number.Order, ({ owner }) => owner)]);
        const pool = (field: (typeof indexed)[number], alive: readonly { readonly owner: number }[]) => alive.flatMap(({ owner }) => Array.getUnsafe(field.owners, owner).entries);
        const bySubstring = (needle: string, alive: readonly { readonly owner: number }[]) =>
            indexed.flatMap((field) =>
                locate(needle, pool(field, alive)).map((hit) => {
                    const { owner, lower } = hit.entry;
                    const start = Array.headNonEmpty(hit.ranges);
                    const left = WORD_CHAR.test(lower[start - 1] ?? '') ? 0 : scores.leftBoundary;
                    const right = WORD_CHAR.test(lower[start + needle.length] ?? '') ? 0 : scores.rightBoundary;
                    return { owner, score: field.weight * (scores.substringBase + (lower === needle ? scores.exact : 0) + (start === 0 ? scores.prefix : 0) + left + right), hit };
                }),
            );

        return (query: string | ReturnType<Grammar<S, F, G>['parse']>) => {
            const parsed = Predicate.isString(query) ? (options.grammar ?? Grammar.empty).parse(query) : query;
            const filters = parsed.filters.map((filter) => ({ filter, folded: foldLower(filter.value), target: Record.get(fieldByKey, filter.key) }));
            const sought = Array.filterMap(filters, ({ filter, folded, target }) => (!filter.negated && Option.isSome(target) ? Result.succeed({ folded, target: target.value }) : Result.failVoid));
            const negatedTerms = Array.filter(parsed.negated.map(foldLower), String.isNonEmpty);
            const initial = candidates.flatMap((item, owner) =>
                parsed.scopes.every((scope) => options.matchesScope?.(item, scope) ?? true) &&
                filters.every(({ filter, folded, target }) => options.matchesFilter?.(item, filter) ?? (Option.isNone(target) || (String.isNonEmpty(folded) && hasText(target.value, owner, folded)) !== filter.negated)) &&
                negatedTerms.every((term) => indexed.every((field) => !hasText(field, owner, term)))
                    ? [{ owner, item, score: 0, hits: Chunk.fromIterable(sought.flatMap(({ folded, target }) => locate(folded, Array.getUnsafe(target.owners, owner).entries))) }]
                    : [],
            );
            const afterPhrases = narrow(initial, Array.filter(parsed.phrases.map(foldLower), String.isNonEmpty), bySubstring);
            const terms = Array.filter(parsed.terms.map(stripDashes), String.isNonEmpty);
            const afterTerms = narrow(afterPhrases, terms, (needle, alive) =>
                Array.match(fuzzy.split(needle), {
                    onEmpty: () => bySubstring(needle.toLowerCase(), alive),
                    onNonEmpty: () =>
                        indexed.flatMap((field) => {
                            const active = pool(field, alive);
                            const haystack = active.map(Struct.get('folded'));
                            return fuzzySearch(fuzzy, { haystack, needle, outOfOrder: 0 }, (info, position, index) => {
                                const entry = Array.getUnsafe(active, index);
                                const intra = Array.getUnsafe(info.intraIns, position);
                                const score =
                                    scores.base +
                                    (entry.folded.length === needle.length && intra === 0 ? scores.exact : 0) +
                                    (Array.getUnsafe(info.start, position) === 0 && intra === 0 ? scores.prefix : 0) +
                                    (Array.getUnsafe(info.terms, position) > 0 ? scores.wholeTerm : 0) +
                                    Number.max(Array.getUnsafe(info.interLft2, position) > 0 ? scores.leftBoundary : 0, Array.getUnsafe(info.interLft1, position) > 0 ? scores.leftSubBoundary : 0) +
                                    Number.max(Array.getUnsafe(info.interRgt2, position) > 0 ? scores.rightBoundary : 0, Array.getUnsafe(info.interRgt1, position) > 0 ? scores.rightSubBoundary : 0) +
                                    (intra === 0 ? scores.contiguous : -Number.min(scores.maxIntraPenalty, intra));
                                return { owner: entry.owner, score: field.weight * score, hit: { entry, ranges: Array.getUnsafe(info.ranges, position) } };
                            });
                        }),
                }),
            );
            const joined = terms.join(' ');
            const bonuses = Map.groupBy(
                terms.length >= 2 && Array.isReadonlyArrayNonEmpty(afterTerms) && fuzzy.split(joined).length >= 2
                    ? indexed.flatMap((field) => {
                          const active = pool(field, afterTerms);
                          const haystack = active.map(Struct.get('folded'));
                          return modes.flatMap((mode) =>
                              fuzzySearch(fuzzy, { haystack, needle: joined, outOfOrder: mode }, (info, position, index) => ({
                                  owner: Array.getUnsafe(active, index).owner,
                                  bonus: field.weight * (scores.proximityBase + Number.max(0, scores.proximityCeiling - Number.max(0, Array.getUnsafe(info.interIns, position) - (terms.length - 1)) * scores.proximityStep) + (mode === 0 ? scores.inOrder : 0)),
                              })),
                          );
                      })
                    : [],
                Struct.get('owner'),
            );
            const ranked = Array.sort(
                afterTerms.map((state) => ({ ...state, score: state.score + UndefinedOr.match(bonuses.get(state.owner), { onUndefined: () => 0, onDefined: (found) => Number.ReducerMax.combineAll(Array.map(found, Struct.get('bonus'))) }) })),
                ownerOrder,
            );
            return {
                length: ranked.length,
                get: (index: number) => Option.map(Array.get(ranked, index), Struct.get('item')),
                rank: (): readonly A[] => ranked.map(Struct.get('item')),
                matches: (window?: { readonly offset?: number; readonly limit?: number }) => {
                    const visible = UndefinedOr.match(window, { onUndefined: () => ranked, onDefined: ({ offset = 0, limit = ranked.length }) => ranked.slice(offset, offset + limit) });
                    return visible.map(({ owner, score, hits, item }) => {
                        const byEntry = Map.groupBy(hits, Struct.get('entry'));
                        const spans = Struct.map(
                            indexedRecord,
                            Struct.lambda<ResolveSpans<A>>((field) => {
                                const { listed, entries } = Array.getUnsafe(field.owners, owner);
                                const resolved = entries.map((entry) => UndefinedOr.match(byEntry.get(entry), { onUndefined: Array.empty, onDefined: (found) => mergeRanges(projectRanges(graphemes, entry.text, found.flatMap(Struct.get('ranges')))) }));
                                return listed ? resolved : Array.getUnsafe(resolved, 0);
                            }),
                        );
                        return { item, score, spans };
                    });
                },
            };
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexField = <A, V extends string | readonly string[]>(candidates: readonly A[], { value, weight }: { readonly value: (item: A) => V; readonly weight: number }) => ({
    value,
    weight,
    owners: candidates.map((item, owner) => {
        const raw = value(item);
        return {
            listed: Array.isArray(raw),
            entries: Array.ensure(raw).map((text) => {
                const folded = fold(text);
                return { owner, text, folded, lower: folded.toLowerCase() };
            }),
        };
    }),
});

const fold = (text: string): string => Digits.fold(text.normalize('NFKD').replaceAll(COMBINING_MARKS, ''));

const foldLower = (text: string): string => fold(text).toLowerCase();

const stripDashes = (text: string): string => fold(text).replaceAll(LEADING_DASHES, '');

const hasText = (field: { readonly owners: readonly { readonly entries: readonly { readonly lower: string }[] }[] }, owner: number, needle: string): boolean => Array.getUnsafe(field.owners, owner).entries.some(({ lower }) => lower.includes(needle));

const mergeRanges = (spans: Iterable<readonly [start: number, end: number]>): readonly (readonly [start: number, end: number])[] =>
    Chunk.toReadonlyArray(
        Array.reduce(Array.sort(spans, SPAN_ORDER), Chunk.empty<readonly [start: number, end: number]>(), (merged, [start, end]) =>
            merged.pipe(
                Chunk.last,
                Option.filter(([, last]) => start <= last),
                Option.match({ onNone: () => merged.pipe(Chunk.append([start, end] as const)), onSome: ([first, last]) => merged.pipe(Chunk.dropRight(1), Chunk.append([first, Number.max(last, end)] as const)) }),
            ),
        ),
    );

const projectRanges = (graphemes: Intl.Segmenter, text: string, ranges: readonly number[]) => {
    const units = Array.fromIterable(Iterable.flatMap(graphemes.segment(text), (cluster) => Array.Array.from({ length: fold(cluster.segment).length }, () => cluster)));
    return Array.chunksOf(ranges, 2).flatMap(([from, to = 0]) =>
        Array.get(units, from).pipe(
            Option.zipWith(Array.get(units, to - 1), (first, last) => [first.index, last.index + last.segment.length] as const),
            Option.toArray,
        ),
    );
};

const fuzzySearch = <A>(fuzzy: UFuzzy, { haystack, needle, outOfOrder }: { readonly haystack: string[]; readonly needle: string; readonly outOfOrder: number }, read: (info: UFuzzy.Info, position: number, index: number) => A) => {
    const [, info, order] = fuzzy.search(haystack, needle, outOfOrder, Number.Number.POSITIVE_INFINITY);
    return info === null ? [] : order.map((position) => read(info, position, Array.getUnsafe(info.idx, position)));
};

const narrow = <A, H, T>(
    states: readonly { readonly owner: number; readonly item: A; readonly score: number; readonly hits: Chunk.Chunk<H> }[],
    inputs: readonly T[],
    match: (input: T, alive: Array.NonEmptyReadonlyArray<{ readonly owner: number }>) => readonly { readonly owner: number; readonly score: number; readonly hit: H }[],
) =>
    Array.reduce(inputs, states, (alive, input) =>
        Array.match(alive, {
            onEmpty: Array.empty,
            onNonEmpty: (current) => {
                const byOwner = Map.groupBy(match(input, current), Struct.get('owner'));
                return current.flatMap((state) =>
                    UndefinedOr.match(byOwner.get(state.owner), {
                        onUndefined: Array.empty,
                        onDefined: (matched) => [{ ...state, score: state.score + Number.ReducerMax.combineAll(Iterable.map(matched, Struct.get('score'))), hits: Chunk.appendAll(state.hits, Chunk.fromIterable(Iterable.map(matched, Struct.get('hit')))) }],
                    }),
                );
            },
        }),
    );

const locate = <E extends { readonly lower: string }>(needle: string, entries: readonly E[]) =>
    String.isEmpty(needle)
        ? []
        : entries.flatMap((entry) => {
              const ranges = Array.unfold(0, (cursor) => Option.liftPredicate(entry.lower.indexOf(needle, cursor), (at) => at !== -1).pipe(Option.map((at) => [[at, at + needle.length] as const, at + needle.length] as const))).flat();
              return Array.isArrayNonEmpty(ranges) ? [{ entry, ranges }] : [];
          });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Query };
