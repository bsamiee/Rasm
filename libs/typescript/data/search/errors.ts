import { ReasonError } from '@rasm/errors/reason';
import { Format } from '@rasm/format/format';
import { Array, Effect, ErrorReporter, flow, Option, Record, Schema, SchemaGetter, String, Struct } from 'effect';
import { Query } from '#/query';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMITS = { nearest: 8, candidates: 100 } as const;

// --- [ERRORS] --------------------------------------------------------------------------

class SearchError extends Schema.TaggedError<SearchError, { readonly brand: unique symbol }>()('SearchError', { reason: Schema.TaggedUnion({ Missing: {}, Ambiguous: {} }), subject: Schema.String, query: Schema.OptionFromOptionalKey(Schema.String), candidates: Schema.Array(Schema.String), message: Schema.String }) {
    // --- [CONSTRUCTORS]

    static readonly #format = new Format({ locales: 'en' });
    static readonly of = ({ reason = { _tag: 'Missing' }, subject, query = Option.none(), candidates = [] }: Pick<SearchError, 'subject'> & Partial<Pick<SearchError, 'reason' | 'query' | 'candidates'>>) => {
        const wanted = query.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
        const listing = (items: readonly string[], limit: number) => {
            const [shown, rest] = Array.splitAt(items, limit);
            return SearchError.#format.list([...shown, ...Array.match(rest, { onEmpty: Array.empty, onNonEmpty: (more) => [SearchError.#format.count(more.length, { other: 'more' })] })]);
        };
        const refused = `${reason._tag === 'Missing' ? 'No' : 'Multiple'} ${subject}${Option.match(wanted, { onNone: () => '', onSome: (text) => ` matching ${text}` })}`;
        const listed = () => `${refused}, candidates: ${listing(candidates, LIMITS.candidates)}`;
        return SearchError.make({
            reason,
            subject,
            query,
            candidates,
            message: Array.match(candidates, {
                onEmpty: () => refused,
                onNonEmpty: (all) =>
                    Option.match(wanted, {
                        onNone: listed,
                        onSome: (text) =>
                            Array.match(Query.default.index(all, Array.of).rank(text), {
                                onNonEmpty: (nearest) => `${refused}, nearest: ${listing(nearest, LIMITS.nearest)}`,
                                onEmpty: () => (all.length > LIMITS.nearest ? `${refused}, none of ${SearchError.#format.count(all.length, { other: 'candidates' })} is near` : listed()),
                            }),
                    }),
            }),
        });
    };

    // --- [SCHEMAS]

    static readonly Stated = Schema.Struct(Struct.omit(SearchError.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(SearchError), { decode: SchemaGetter.transform(SearchError.of), encode: SchemaGetter.passthroughSubtype() }));

    // --- [LOOKUPS]

    static readonly single = <A>(candidates: Iterable<A>, { subject, query = Option.none(), names }: Pick<SearchError, 'subject'> & Partial<Pick<SearchError, 'query'>> & { readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string> }): Effect.Effect<A, SearchError> => {
        const all = Array.fromIterable(candidates);
        const matched = Option.match(query, { onNone: () => all, onSome: (wanted) => all.filter(flow(names, Array.containsWith(Query.default.equivalence)(wanted))) });
        const primary = flow(names, Array.headNonEmpty);
        return Array.match(matched, {
            onEmpty: () => Effect.failSync(() => SearchError.of({ subject, query, candidates: Array.dedupe(all.map(primary)) })),
            onNonEmpty: (found) => (found.length === 1 ? Effect.succeed(Array.headNonEmpty(found)) : Effect.failSync(() => SearchError.of({ subject, query, reason: { _tag: 'Ambiguous' }, candidates: found.map(primary) }))),
        });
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
