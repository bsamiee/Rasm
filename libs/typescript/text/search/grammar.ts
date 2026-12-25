import { Array, Data, Record, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ESCAPED_CHAR = /\\(?<escaped>.)/gv;
const TOKEN = /(?<![^\s"])(?<minus>-(?=[^\s\-]))?(?<body>(?:(?<name>[^\s":]+):)?(?:"(?<quoted>(?:\\.|[^"\\])*)(?:"|\\?$)|(?<bare>\S+)))/gv;

// --- [TYPES] ---------------------------------------------------------------------------

type Token<S extends string, K extends string> = { readonly span: readonly [start: number, end: number] } & (
    | { readonly _tag: 'Scope'; readonly scope: S }
    | { readonly _tag: 'Filter'; readonly key: K; readonly value: string; readonly negated: boolean }
    | { readonly _tag: 'Negated' | 'Phrase' | 'Term'; readonly value: string }
);

class Grammar<in A = unknown, S extends string = never, F extends string = never, G extends string = never> extends Data.Class<{
    readonly scopes?: Record.ReadonlyRecord<S, { readonly tokens: readonly string[]; readonly matches?: (item: A) => boolean }>;
    readonly fields?: Record.ReadonlyRecord<F, { readonly aliases?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }>;
    readonly flags?: Record.ReadonlyRecord<G, { readonly key: string; readonly values?: readonly string[]; readonly matches?: (item: A, value: string) => boolean }>;
}> {
    readonly #scopes = rowsOf(this.scopes).flatMap(([scope, { tokens, matches }]) => tokens.map((token) => ({ name: token.toLowerCase(), scope, matches })));
    readonly #filters = [
        ...rowsOf(this.flags).map(([key, { key: name, values, matches }]) => ({ name: name.toLowerCase(), key, matches, values: UndefinedOr.map(values, (listed) => new Set(listed.map((value) => value.toLowerCase()))) })),
        ...rowsOf(this.fields).flatMap(([key, { aliases = [], matches }]) => [key, ...aliases].map((name) => ({ name: name.toLowerCase(), key, matches, values: undefined }))),
    ];

    accepts(item: A, { scopes, filters }: Pick<ReturnType<Grammar<A, S, F, G>['parse']>, 'scopes' | 'filters'>): boolean {
        return scopes.every((wanted) => this.#scopes.find(({ scope }) => scope === wanted)?.matches?.(item) ?? true) && filters.every(({ key: wanted, value, negated }) => (this.#filters.find(({ key }) => key === wanted)?.matches?.(item, value) ?? !negated) !== negated);
    }

    parse(input: string) {
        const tokens = Array.fromIterable(input.matchAll(TOKEN)).flatMap(({ 0: token, index, groups }): readonly Token<S, F | G>[] => {
            const { minus, body = '', name = '', quoted, bare = '' } = groups ?? {};
            const span = [index, index + token.length] as const;
            const negated = minus !== undefined;
            const value = quoted?.replaceAll(ESCAPED_CHAR, '$<escaped>') ?? bare;
            const [asked, given, held] = [body, name, value].map((text) => text.toLowerCase());
            const scope = negated ? undefined : this.#scopes.find(({ name: prefix }) => prefix === asked);
            const filter = value === '' ? undefined : this.#filters.find(({ name: known, values }) => known === given && (values?.has(held ?? '') ?? true));
            const text = name === '' ? value : body;
            const written = name === '' && quoted !== undefined ? 'Phrase' : 'Term';
            return Array.fromNullishOr<Token<S, F | G> | undefined>(
                UndefinedOr.map(scope, ({ scope: found }) => ({ _tag: 'Scope', scope: found, span }) as const) ?? UndefinedOr.map(filter, ({ key }) => ({ _tag: 'Filter', key, value, negated, span }) as const) ?? (text === '' ? undefined : { _tag: negated ? 'Negated' : written, value: text, span }),
            );
        });
        const valuesOf = (...tags: readonly ('Negated' | 'Phrase' | 'Term')[]) => tokens.flatMap((span) => (span._tag !== 'Scope' && tags.some((tag) => tag === span._tag) ? [span.value] : []));
        return {
            scopes: Array.dedupe(tokens.filter((span) => span._tag === 'Scope').map(({ scope }) => scope)),
            filters: tokens.filter((span) => span._tag === 'Filter').map(({ key, value, negated }) => ({ key, value, negated })),
            negated: valuesOf('Negated'),
            phrases: valuesOf('Phrase'),
            terms: valuesOf('Term'),
            freeText: valuesOf('Phrase', 'Term').join(' '),
            tokens,
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rowsOf = <K extends string, A>(record: Record.ReadonlyRecord<K, A> | undefined) => UndefinedOr.match(record, { onUndefined: Array.empty<[K, A]>, onDefined: Record.toEntries });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Grammar };
