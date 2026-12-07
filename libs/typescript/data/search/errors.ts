import { Format } from '@rasm/format/format';
import { Array, Effect, ErrorReporter, Function, flow, type LogLevel, Option, Predicate, Record, Result, Schema, SchemaGetter, String, Struct } from 'effect';
import { Query } from '#/query';

// --- [TYPES] ---------------------------------------------------------------------------

type Lookup<A> = Pick<Unmatched, 'subject'> & Partial<Pick<Unmatched, 'query'>> & { readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string> };

// --- [ERRORS] --------------------------------------------------------------------------

class Unmatched extends Schema.TaggedError<Unmatched, { readonly brand: unique symbol }>()('Unmatched', {
    subject: Schema.String,
    query: Schema.OptionFromOptionalKey(Schema.String),
    candidates: Schema.Array(Schema.String),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly #format = new Format({ locales: 'en' });
    static readonly of = ({ subject, query = Option.none(), candidates = [] }: Pick<Unmatched, 'subject'> & Partial<Pick<Unmatched, 'query' | 'candidates'>>) => {
        const wanted = query.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
        const listing = (items: readonly string[], limit: number) => {
            const [shown, rest] = Array.splitAt(items, limit);
            return Unmatched.#format.list([...shown, ...Array.match(rest, { onEmpty: Array.empty, onNonEmpty: (more) => [Unmatched.#format.count(more.length, { other: 'more' })] })]);
        };
        const refused = [`No ${subject}`, ...Option.toArray(wanted).map((text) => `matching ${text}`)].join(' ');
        return Unmatched.make({
            subject,
            query,
            candidates,
            message: Array.match(candidates, {
                onEmpty: () => refused,
                onNonEmpty: (all) =>
                    wanted.pipe(
                        Option.map((text) => Query.default.rank(text, all, Array.of)),
                        Option.filter(Array.isReadonlyArrayNonEmpty),
                        Option.match({
                            onSome: (nearest) => `${refused}, nearest: ${listing(nearest, 8)}`,
                            onNone: () => `${refused}, ${Option.isSome(wanted) && all.length > 8 ? `none of ${Unmatched.#format.count(all.length, { other: 'candidates' })} is near` : `candidates: ${listing(all, 100)}`}`,
                        }),
                    ),
            }),
        });
    };

    // --- [SCHEMAS]

    static readonly Stated = Schema.Struct(Struct.omit(Unmatched.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(Unmatched), { decode: SchemaGetter.transform(Unmatched.of), encode: SchemaGetter.passthroughSubtype() }));

    // --- [LOOKUPS]

    static readonly matching: {
        <A>(lookup: Lookup<A>): (candidates: Iterable<A>) => Effect.Effect<readonly A[], Unmatched>;
        <A>(candidates: Iterable<A>, lookup: Lookup<A>): Effect.Effect<readonly A[], Unmatched>;
    } = Function.dual(2, <A>(candidates: Iterable<A>, { subject, query = Option.none(), names }: Lookup<A>) => {
        const all = Array.fromIterable(candidates);
        return query.pipe(
            Option.match({ onNone: () => all, onSome: (wanted) => all.filter(flow(names, Array.containsWith(Query.default.equivalence)(wanted))) }),
            Result.liftPredicate(
                (matched) => Option.isNone(query) || Array.isReadonlyArrayNonEmpty(matched),
                () => Unmatched.of({ subject, query, candidates: Array.dedupe(all.map(flow(names, Array.headNonEmpty))) }),
            ),
            Effect.fromResult,
        );
    });
    static readonly single: {
        <A>(lookup: Lookup<A>): (candidates: Iterable<A>) => Effect.Effect<A, Unmatched>;
        <A>(candidates: Iterable<A>, lookup: Lookup<A>): Effect.Effect<A, Unmatched>;
    } = Function.dual(2, <A>(candidates: Iterable<A>, { subject, query = Option.none(), names }: Lookup<A>) =>
        Unmatched.matching(candidates, { subject, query, names }).pipe(
            Effect.filterOrFail(Predicate.isTupleOf(1), (matched) => Unmatched.of({ subject: Array.isReadonlyArrayEmpty(matched) ? subject : `single ${subject}`, query, candidates: matched.map(flow(names, Array.headNonEmpty)) })),
            Effect.map(Array.headNonEmpty),
        ),
    );

    // --- [REPORTING]

    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Info';
    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, ...Record.getSomes({ query: this.query }), candidateCount: this.candidates.length };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Unmatched };
