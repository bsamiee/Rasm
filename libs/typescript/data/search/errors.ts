import { ReasonError } from '@rasm/errors/reason';
import { Format } from '@rasm/format/format';
import { Array, Effect, ErrorReporter, flow, Option, Record, Schema, SchemaGetter, String, Struct } from 'effect';
import { Query } from '#/query';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMITS = { nearest: 8, candidates: 100 } as const;

// --- [ERRORS] --------------------------------------------------------------------------

class SearchError extends Schema.TaggedError<SearchError, { readonly brand: unique symbol }>()('SearchError', {
    reason: Schema.TaggedUnion({ Missing: {}, Ambiguous: {} }),
    subject: Schema.String,
    query: Schema.OptionFromOptionalKey(Schema.String),
    candidates: Schema.Array(Schema.String),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly #format = new Format({ locales: 'en' });
    static readonly of = ({ reason = { _tag: 'Missing' }, subject, query = Option.none(), candidates = [] }: Pick<SearchError, 'subject'> & Partial<Pick<SearchError, 'reason' | 'query' | 'candidates'>>) => {
        const wanted = query.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
        const listing = (items: readonly string[], limit: number) => {
            const [shown, rest] = Array.splitAt(items, limit);
            return SearchError.#format.list([...shown, ...Array.match(rest, { onEmpty: Array.empty, onNonEmpty: (more) => [SearchError.#format.count(more.length, { other: 'more' })] })]);
        };
        const refused = [`${reason._tag === 'Missing' ? 'No' : 'Multiple'} ${subject}`, ...Option.toArray(wanted).map((text) => `matching ${text}`)].join(' ');
        return SearchError.make({
            reason,
            subject,
            query,
            candidates,
            message: Array.match(candidates, {
                onEmpty: () => refused,
                onNonEmpty: (all) =>
                    wanted.pipe(
                        Option.map((text) => Query.default.index(all, Array.of).rank(text)),
                        Option.filter(Array.isReadonlyArrayNonEmpty),
                        Option.match({
                            onSome: (nearest) => `${refused}, nearest: ${listing(nearest, LIMITS.nearest)}`,
                            onNone: () => `${refused}, ${Option.isSome(wanted) && all.length > LIMITS.nearest ? `none of ${SearchError.#format.count(all.length, { other: 'candidates' })} is near` : `candidates: ${listing(all, LIMITS.candidates)}`}`,
                        }),
                    ),
            }),
        });
    };

    // --- [SCHEMAS]

    static readonly Stated = Schema.Struct(Struct.omit(SearchError.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(SearchError), { decode: SchemaGetter.transform(SearchError.of), encode: SchemaGetter.passthroughSubtype() }));

    // --- [LOOKUPS]

    static readonly single = <A>(candidates: Iterable<A>, { subject, query = Option.none(), names }: Pick<SearchError, 'subject'> & Partial<Pick<SearchError, 'query'>> & { readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string> }) => {
        const all = Array.fromIterable(candidates);
        const matched = Option.match(query, { onNone: () => all, onSome: (wanted) => all.filter(flow(names, Array.containsWith(Query.default.equivalence)(wanted))) });
        return Effect.fromOption(
            Option.filter(Array.head(matched), () => matched.length === 1),
            () =>
                SearchError.of({
                    subject,
                    query,
                    ...Array.match(matched, {
                        onEmpty: () => ({ reason: { _tag: 'Missing' } as const, candidates: Array.dedupe(all.map(flow(names, Array.headNonEmpty))) }),
                        onNonEmpty: (found) => ({ reason: { _tag: 'Ambiguous' } as const, candidates: found.map(flow(names, Array.headNonEmpty)) }),
                    }),
                }),
        );
    };

    // --- [REPORTING]

    override get [ErrorReporter.severity]() {
        return 'Info' as const;
    }

    override get [ErrorReporter.ignore]() {
        return true;
    }

    override get [ErrorReporter.attributes]() {
        return { ...ReasonError.attributes(this), ...Record.getSomes({ query: this.query }), candidateCount: this.candidates.length };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchError };
