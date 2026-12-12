import { Array, type Data, Filter, Function, Match, Option, Record, String, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOKEN = /-?(?:[^\s":]+:"(?:\\.|[^"\\])*(?:"|$)|"(?:\\.|[^"\\])*(?:"|$)|[^\s]+)/gu;
const ESCAPED_CLOSING_QUOTE = /(?<!\\)(?:\\\\)*\\"$/u;
const ESCAPED_CHAR = /\\(?<escaped>.)/gu;

// --- [MODELS] --------------------------------------------------------------------------

type Span<S extends string, K extends string> = Data.TaggedEnum<{
    Scope: { readonly scope: S; readonly span: readonly [start: number, end: number] };
    Filter: { readonly key: K; readonly value: string; readonly negated: boolean; readonly span: readonly [start: number, end: number] };
    Negated: { readonly value: string; readonly span: readonly [start: number, end: number] };
    Phrase: { readonly value: string; readonly span: readonly [start: number, end: number] };
    Term: { readonly value: string; readonly span: readonly [start: number, end: number] };
}>;

class Grammar<S extends string = never, F extends string = never, G extends string = never> {
    // --- [FIELDS]

    static readonly empty = new Grammar();
    readonly #scopes: ReadonlyMap<string, S>;
    readonly #fields: ReadonlyMap<string, F>;
    readonly #flags: ReadonlyMap<string, readonly { readonly name: G; readonly values: Option.Option<ReadonlySet<string>> }[]>;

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
                const scope = negated ? Option.none() : Option.map(Option.fromUndefinedOr(this.#scopes.get(body.toLowerCase())), (value): Span<S, F | G> => ({ _tag: 'Scope', scope: value, span }));
                const filter = Option.gen(this, function* () {
                    const at = yield* Option.liftPredicate(body.startsWith('"') ? -1 : body.indexOf(':'), (index) => index > 0);
                    const value = yield* Option.liftPredicate(unquote(body.slice(at + 1)), String.isNonEmpty);
                    const prefix = body.slice(0, at).toLowerCase();
                    const key = yield* Array.findFirst(this.#flags.get(prefix) ?? [], ({ values }) => Option.match(values, { onNone: Function.constTrue, onSome: (set) => set.has(value.toLowerCase()) })).pipe(
                        Option.map(({ name }): F | G => name),
                        Option.orElse(() => Option.fromUndefinedOr(this.#fields.get(prefix))),
                    );
                    return { _tag: 'Filter', key, value, negated, span } as const;
                });
                const text = body.startsWith('"') ? Option.map(Option.liftPredicate(unquote(body), String.isNonEmpty), (value): Span<S, F | G> => ({ _tag: negated ? 'Negated' : 'Phrase', value, span })) : Option.some<Span<S, F | G>>({ _tag: negated ? 'Negated' : 'Term', value: body, span });
                return Option.firstSomeOf([scope, filter, text]);
            }),
        );
        const { free, ...parsed } = Array.reduce(
            sourceSpans,
            { scopes: Array.empty<S>(), filters: Array.empty<{ readonly key: F | G; readonly value: string; readonly negated: boolean }>(), negated: Array.empty<string>(), phrases: Array.empty<string>(), terms: Array.empty<string>(), free: Array.empty<string>() },
            (state, entry) =>
                Match.valueTags(entry, {
                    Scope: ({ scope }) => ({ ...state, scopes: Array.contains(state.scopes, scope) ? state.scopes : Array.append(state.scopes, scope) }),
                    Filter: ({ key, value, negated }) => ({ ...state, filters: Array.append(state.filters, { key, value, negated }) }),
                    Negated: ({ value }) => ({ ...state, negated: Array.append(state.negated, value) }),
                    Phrase: ({ value }) => ({ ...state, phrases: Array.append(state.phrases, value), free: Array.append(state.free, value) }),
                    Term: ({ value }) => ({ ...state, terms: Array.append(state.terms, value), free: Array.append(state.free, value) }),
                }),
        );
        return { ...parsed, freeText: free.join(' '), sourceSpans };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unquote = (text: string): string => (text.startsWith('"') ? text.slice(1, text.length > 1 && text.endsWith('"') && !ESCAPED_CLOSING_QUOTE.test(text) ? -1 : text.length).replaceAll(ESCAPED_CHAR, '$<escaped>') : text);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grammar };
