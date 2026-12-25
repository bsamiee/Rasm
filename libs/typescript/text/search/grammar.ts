import { Array, Chunk, type Data, Filter, Function, Match, Option, Record, String, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ESCAPED_CHAR = /\\(?<escaped>.)/gv;
const ESCAPED_CLOSING_QUOTE = /(?<!\\)(?:\\\\)*\\"$/v;
const TOKEN = /(?<![^\s"])-?(?:[^\s":]+:"(?:\\.|[^"\\])*(?:"|$)|"(?:\\.|[^"\\])*(?:"|$)|\S+)/gv;

// --- [TYPES] ---------------------------------------------------------------------------

type Span<S extends string, K extends string> = { readonly span: readonly [start: number, end: number] } & Data.TaggedEnum<{ Scope: { readonly scope: S }; Filter: { readonly key: K; readonly value: string; readonly negated: boolean } } & Record<'Negated' | 'Phrase' | 'Term', { readonly value: string }>>;

class Grammar<in A = unknown, S extends string = never, F extends string = never, G extends string = never> {
    static readonly empty = new Grammar();
    readonly #scopes: ReadonlyMap<string, S>;
    readonly #fields: ReadonlyMap<string, F>;
    readonly #flags: ReadonlyMap<string, readonly { readonly name: G; readonly values: Option.Option<ReadonlySet<string>> }[]>;
    readonly #scopeTests: ReadonlyMap<string, ((item: A) => boolean) | undefined>;
    readonly #filterTests: ReadonlyMap<string, ((item: A, value: string) => boolean) | undefined>;
    readonly #collect = Match.fn((_state: ReturnType<typeof emptyParsed<S, F | G>>, span: Span<S, F | G>) => span).pipe(
        Match.tagsExhaustive({
            Scope: ({ scope }, state) => ({ ...state, scopes: Chunk.append(state.scopes, scope) }),
            Filter: ({ key, value, negated }, state) => ({ ...state, filters: Chunk.append(state.filters, { key, value, negated }) }),
            Negated: ({ value }, state) => ({ ...state, negated: Chunk.append(state.negated, value) }),
            Phrase: ({ value }, state) => ({ ...state, phrases: Chunk.append(state.phrases, value), free: Chunk.append(state.free, value) }),
            Term: ({ value }, state) => ({ ...state, terms: Chunk.append(state.terms, value), free: Chunk.append(state.free, value) }),
        }),
    );

    constructor({
        scopes,
        fields,
        flags,
    }: {
        readonly scopes?: Record.ReadonlyRecord<S, { readonly prefixes: readonly string[]; readonly matches?: (item: A) => boolean }>;
        readonly fields?: Record.ReadonlyRecord<F, { readonly aliases?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }>;
        readonly flags?: Record.ReadonlyRecord<G, { readonly key: string; readonly values?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }>;
    } = {}) {
        const scopeRows = UndefinedOr.match(scopes, { onUndefined: Array.empty, onDefined: Record.toEntries });
        const fieldRows = UndefinedOr.match(fields, { onUndefined: Array.empty, onDefined: Record.toEntries });
        const flagRows = UndefinedOr.match(flags, { onUndefined: Array.empty, onDefined: Record.toEntries });
        this.#scopes = new Map(scopeRows.flatMap(([scope, { prefixes }]) => prefixes.map((prefix) => [prefix.toLowerCase(), scope] as const)));
        this.#fields = new Map(fieldRows.flatMap(([field, { aliases = [] }]) => [field, ...aliases].map((name) => [name.toLowerCase(), field] as const)));
        this.#flags = Map.groupBy(
            flagRows.map(([name, { key, values }]) => ({ key: key.toLowerCase(), name, values: Option.map(Option.fromUndefinedOr(values), (list) => new Set(list.map((value) => value.toLowerCase()))) })),
            ({ key }) => key,
        );
        this.#scopeTests = new Map(scopeRows.map(([scope, { matches }]) => [scope, matches] as const));
        this.#filterTests = new Map([...fieldRows, ...flagRows].map(([key, { matches }]) => [key, matches] as const));
    }

    accepts(item: A, { scopes, filters }: Pick<ReturnType<Grammar<A, S, F, G>['parse']>, 'scopes' | 'filters'>, holds: (filter: { readonly key: F | G; readonly value: string; readonly negated: boolean }) => boolean | undefined = Function.constUndefined): boolean {
        return scopes.every((scope) => this.#scopeTests.get(scope)?.(item) ?? true) && filters.every((filter) => (this.#filterTests.get(filter.key)?.(item, filter.value) ?? holds(filter) ?? !filter.negated) !== filter.negated);
    }

    parse(input: string) {
        const sourceSpans = Array.filterMap(
            input.matchAll(TOKEN),
            Filter.fromPredicateOption((match): Option.Option<Span<S, F | G>> => {
                const [token] = match;
                const span = [match.index, match.index + token.length] as const;
                const negated = token.length > 1 && token.startsWith('-') && !token.startsWith('--');
                const body = negated ? token.slice(1) : token;
                const quoted = body.startsWith('"');
                const kind = quoted ? 'Phrase' : 'Term';
                return (negated ? Option.none<Span<S, F | G>>() : Option.map(Option.fromUndefinedOr(this.#scopes.get(body.toLowerCase())), (value): Span<S, F | G> => ({ _tag: 'Scope', scope: value, span }))).pipe(
                    Option.orElse(() =>
                        Option.gen(this, function* () {
                            const at = yield* Option.liftPredicate(quoted ? -1 : body.indexOf(':'), (index) => index > 0);
                            const value = yield* Option.liftPredicate(unquote(body.slice(at + 1)), String.isNonEmpty);
                            const prefix = body.slice(0, at).toLowerCase();
                            const lower = value.toLowerCase();
                            const key = yield* Array.findFirst(this.#flags.get(prefix) ?? [], ({ values }) => Option.match(values, { onNone: Function.constTrue, onSome: (set) => set.has(lower) })).pipe(
                                Option.map(({ name }): F | G => name),
                                Option.orElse(() => Option.fromUndefinedOr(this.#fields.get(prefix))),
                            );
                            return { _tag: 'Filter', key, value, negated, span } as const;
                        }),
                    ),
                    Option.orElse(() => Option.map(Option.liftPredicate(unquote(body), String.isNonEmpty), (value): Span<S, F | G> => ({ _tag: negated ? 'Negated' : kind, value, span }))),
                );
            }),
        );
        const { scopes, filters, negated, phrases, terms, free } = Array.reduce(sourceSpans, emptyParsed<S, F | G>(), this.#collect);
        return { scopes: scopes.pipe(Chunk.toReadonlyArray, Array.dedupe), filters: Chunk.toReadonlyArray(filters), negated: Chunk.toReadonlyArray(negated), phrases: Chunk.toReadonlyArray(phrases), terms: Chunk.toReadonlyArray(terms), freeText: Chunk.toReadonlyArray(free).join(' '), sourceSpans };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const emptyParsed = <S extends string, K extends string>() => ({ scopes: Chunk.empty<S>(), filters: Chunk.empty<{ readonly key: K; readonly value: string; readonly negated: boolean }>(), negated: Chunk.empty<string>(), phrases: Chunk.empty<string>(), terms: Chunk.empty<string>(), free: Chunk.empty<string>() });

const unquote = (text: string): string => (text.startsWith('"') ? text.slice(1, text.length > 1 && text.endsWith('"') && !ESCAPED_CLOSING_QUOTE.test(text) ? -1 : text.length).replaceAll(ESCAPED_CHAR, '$<escaped>') : text);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grammar };
