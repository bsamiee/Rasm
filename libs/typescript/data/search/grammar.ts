import { Array, Chunk, type Data, Filter, Function, Match, Option, Record, String, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Span<S extends string, K extends string> = Data.TaggedEnum<{
    Scope: { readonly scope: S; readonly span: readonly [start: number, end: number] };
    Filter: { readonly key: K; readonly value: string; readonly negated: boolean; readonly span: readonly [start: number, end: number] };
    Negated: { readonly value: string; readonly span: readonly [start: number, end: number] };
    Phrase: { readonly value: string; readonly span: readonly [start: number, end: number] };
    Term: { readonly value: string; readonly span: readonly [start: number, end: number] };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOKEN = /(?<![^\s"])-?(?:[^\s":]+:"(?:\\.|[^"\\])*(?:"|$)|"(?:\\.|[^"\\])*(?:"|$)|[^\s]+)/gu;
const ESCAPED_CLOSING_QUOTE = /(?<!\\)(?:\\\\)*\\"$/u;
const ESCAPED_CHAR = /\\(?<escaped>.)/gu;

// --- [MODELS] --------------------------------------------------------------------------

class Grammar<S extends string = never, F extends string = never, G extends string = never> {
    // --- [FIELDS]

    static readonly #makeCollector = <Scope extends string, Key extends string>() =>
        Match.typeTags<Span<Scope, Key>, (state: ReturnType<typeof emptyParsed<Scope, Key>>) => ReturnType<typeof emptyParsed<Scope, Key>>>()({
            Scope:
                ({ scope }) =>
                (state) => ({ ...state, scopes: Chunk.append(state.scopes, scope) }),
            Filter:
                ({ key, value, negated }) =>
                (state) => ({ ...state, filters: Chunk.append(state.filters, { key, value, negated }) }),
            Negated:
                ({ value }) =>
                (state) => ({ ...state, negated: Chunk.append(state.negated, value) }),
            Phrase:
                ({ value }) =>
                (state) => ({ ...state, phrases: Chunk.append(state.phrases, value), free: Chunk.append(state.free, value) }),
            Term:
                ({ value }) =>
                (state) => ({ ...state, terms: Chunk.append(state.terms, value), free: Chunk.append(state.free, value) }),
        });
    static readonly empty = new Grammar();
    readonly #scopes: ReadonlyMap<string, S>;
    readonly #fields: ReadonlyMap<string, F>;
    readonly #flags: ReadonlyMap<string, readonly { readonly name: G; readonly values: Option.Option<ReadonlySet<string>> }[]>;
    readonly #collect = Grammar.#makeCollector<S, F | G>();

    // --- [CONSTRUCTORS]

    constructor(
        options: { readonly scopes?: Record<S, { readonly prefixes: readonly string[] }> | undefined; readonly fields?: Record<F, { readonly aliases?: readonly string[] | undefined }> | undefined; readonly flags?: Record<G, { readonly key: string; readonly values?: readonly string[] | undefined }> | undefined } = {},
    ) {
        this.#scopes = new Map(UndefinedOr.match(options.scopes, { onUndefined: Array.empty, onDefined: (scopes) => Record.toEntries(scopes).flatMap(([scope, { prefixes }]) => prefixes.map((prefix) => [prefix.toLowerCase(), scope] as const)) }));
        this.#fields = new Map(UndefinedOr.match(options.fields, { onUndefined: Array.empty, onDefined: (fields) => Record.toEntries(fields).flatMap(([field, { aliases = [] }]) => [field, ...aliases].map((name) => [name.toLowerCase(), field] as const)) }));
        this.#flags = Map.groupBy(
            UndefinedOr.match(options.flags, { onUndefined: Array.empty, onDefined: (flags) => Record.toEntries(flags).map(([name, { key, values }]) => ({ key: key.toLowerCase(), name, values: Option.map(Option.fromUndefinedOr(values), (list) => new Set(list.map((value) => value.toLowerCase()))) })) }),
            ({ key }) => key,
        );
    }

    // --- [OPERATIONS]

    parse(input: string) {
        const sourceSpans = Array.filterMap(
            input.matchAll(TOKEN),
            Filter.fromPredicateOption((match): Option.Option<Span<S, F | G>> => {
                const [token] = match;
                const span = [match.index, match.index + token.length] as const;
                const negated = token.length > 1 && token.startsWith('-') && !token.startsWith('--');
                const body = negated ? token.slice(1) : token;
                return (negated ? Option.none<Span<S, F | G>>() : Option.map(Option.fromUndefinedOr(this.#scopes.get(body.toLowerCase())), (value): Span<S, F | G> => ({ _tag: 'Scope', scope: value, span }))).pipe(
                    Option.orElse(() =>
                        Option.gen(this, function* () {
                            const at = yield* Option.liftPredicate(body.startsWith('"') ? -1 : body.indexOf(':'), (index) => index > 0);
                            const value = yield* Option.liftPredicate(unquote(body.slice(at + 1)), String.isNonEmpty);
                            const prefix = body.slice(0, at).toLowerCase();
                            const key = yield* Array.findFirst(this.#flags.get(prefix) ?? [], ({ values }) => Option.match(values, { onNone: Function.constTrue, onSome: (set) => set.has(value.toLowerCase()) })).pipe(
                                Option.map(({ name }): F | G => name),
                                Option.orElse(() => Option.fromUndefinedOr(this.#fields.get(prefix))),
                            );
                            return { _tag: 'Filter', key, value, negated, span } as const;
                        }),
                    ),
                    Option.orElse(() => (body.startsWith('"') ? Option.map(Option.liftPredicate(unquote(body), String.isNonEmpty), (value): Span<S, F | G> => ({ _tag: negated ? 'Negated' : 'Phrase', value, span })) : Option.some<Span<S, F | G>>({ _tag: negated ? 'Negated' : 'Term', value: body, span }))),
                );
            }),
        );
        const { scopes, filters, negated, phrases, terms, free } = Array.reduce(sourceSpans, emptyParsed<S, F | G>(), (state, entry) => this.#collect(entry)(state));
        return {
            scopes: scopes.pipe(Chunk.toReadonlyArray, Array.dedupe),
            filters: Chunk.toReadonlyArray(filters),
            negated: Chunk.toReadonlyArray(negated),
            phrases: Chunk.toReadonlyArray(phrases),
            terms: Chunk.toReadonlyArray(terms),
            freeText: Chunk.toReadonlyArray(free).join(' '),
            sourceSpans,
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const emptyParsed = <S extends string, K extends string>() => ({
    scopes: Chunk.empty<S>(),
    filters: Chunk.empty<{ readonly key: K; readonly value: string; readonly negated: boolean }>(),
    negated: Chunk.empty<string>(),
    phrases: Chunk.empty<string>(),
    terms: Chunk.empty<string>(),
    free: Chunk.empty<string>(),
});

const unquote = (text: string): string => (text.startsWith('"') ? text.slice(1, text.length > 1 && text.endsWith('"') && !ESCAPED_CLOSING_QUOTE.test(text) ? -1 : text.length).replaceAll(ESCAPED_CHAR, '$<escaped>') : text);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grammar };
