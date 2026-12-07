import { Format } from '@rasm/format/format';
import { Array, Effect, ErrorReporter, Function, flow, type LogLevel, Option, Predicate, Schema, SchemaGetter, String, Struct } from 'effect';
import { Query } from '#/query';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FORMAT = new Format({ locales: 'en' });
const LIMITS = { listed: 100, nearest: 8 } as const;

// --- [ERRORS] --------------------------------------------------------------------------

class Unmatched extends Schema.TaggedError<Unmatched, { readonly brand: unique symbol }>()('Unmatched', {
    subject: Schema.String,
    query: Schema.OptionFromOptionalKey(Schema.String),
    candidates: Schema.Array(Schema.String),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = ({ subject, query = Option.none(), candidates = [] }: { readonly subject: string; readonly query?: Option.Option<string>; readonly candidates?: readonly string[] }) =>
        Unmatched.make({
            subject,
            query,
            candidates,
            message: Option.match(query.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty)), {
                onNone: () =>
                    Array.match(candidates, {
                        onEmpty: () => `No ${subject}`,
                        onNonEmpty: (nonEmpty) => `No ${subject}, candidates: ${Unmatched.#listing(nonEmpty, LIMITS.listed)}`,
                    }),
                onSome: (wanted) => {
                    const refused = `No ${subject} matching ${wanted}`;
                    return Array.match(candidates, {
                        onEmpty: () => refused,
                        onNonEmpty: (nonEmpty) =>
                            Array.match(Query.rank(wanted, nonEmpty, Array.of), {
                                onNonEmpty: (ranked) => `${refused}, nearest: ${Unmatched.#listing(ranked, LIMITS.nearest)}`,
                                onEmpty: () => (nonEmpty.length > LIMITS.nearest ? `${refused}, none of ${FORMAT.count(nonEmpty.length, { other: 'candidates' })} is near` : `${refused}, candidates: ${FORMAT.list(nonEmpty)}`),
                            }),
                    });
                },
            }),
        });

    // --- [SCHEMAS]

    static readonly Stated = Schema.Struct(Struct.omit(Unmatched.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(Unmatched), { decode: SchemaGetter.transform(Unmatched.of), encode: SchemaGetter.passthroughSubtype() }));

    // --- [OPERATIONS]

    static readonly matching: {
        <A>(subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): (candidates: Iterable<A>) => Effect.Effect<readonly A[], Unmatched>;
        <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): Effect.Effect<readonly A[], Unmatched>;
    } = Function.dual(4, <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>) => {
        const all = Array.fromIterable(candidates);
        return Option.match(query, {
            onNone: () => Effect.succeed(all),
            onSome: (wanted) => {
                const matched = all.filter(flow(names, Array.containsWith(Query.Equivalence)(wanted)));
                return Array.isReadonlyArrayNonEmpty(matched) ? Effect.succeed(matched) : Unmatched.of({ subject, query, candidates: Array.dedupe(all.map(flow(names, Array.headNonEmpty))) });
            },
        });
    });
    static readonly single: {
        <A>(subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): (candidates: Iterable<A>) => Effect.Effect<A, Unmatched>;
        <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): Effect.Effect<A, Unmatched>;
    } = Function.dual(4, <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>) =>
        Unmatched.matching(candidates, subject, query, names).pipe(
            Effect.filterOrFail(Predicate.isTupleOf(1), (matched) => Unmatched.of({ subject: Array.isReadonlyArrayEmpty(matched) ? subject : `single ${subject}`, query, candidates: matched.map(flow(names, Array.headNonEmpty)) })),
            Effect.map(Array.headNonEmpty),
        ),
    );
    static readonly #listing = (items: readonly string[], limit: number) => FORMAT.list(items.length > limit ? [...Array.take(items, limit), FORMAT.count(items.length - limit, { other: 'more' })] : items);

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Info';
    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, ...Option.match(this.query, { onNone: () => ({}), onSome: (query) => ({ query }) }), candidateCount: this.candidates.length };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Unmatched };
