import { Format } from '@rasm/format';
import { Array, Effect, ErrorReporter, Function, flow, type LogLevel, Option, Predicate, Schema, SchemaGetter, Struct } from 'effect';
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
    static readonly #listing = (items: readonly string[], limit: number) => FORMAT.list(items.length > limit ? [...Array.take(items, limit), FORMAT.count(items.length - limit, { other: 'more' })] : items);
    static readonly of = ({ subject, query = Option.none(), candidates = [] }: { readonly subject: string; readonly query?: Option.Option<string>; readonly candidates?: readonly string[] }) => {
        const refused = Option.match(query, { onNone: () => `No ${subject}`, onSome: (wanted) => `No ${subject} matching ${wanted}` });
        const listed = Option.match(query, {
            onNone: () => [`candidates: ${Unmatched.#listing(candidates, LIMITS.listed)}`],
            onSome: (wanted) =>
                Array.match(Query.rank(wanted, candidates, Array.of), {
                    onNonEmpty: (ranked) => [`nearest: ${Unmatched.#listing(ranked, LIMITS.nearest)}`],
                    onEmpty: () => (candidates.length > LIMITS.nearest ? [] : [`candidates: ${Unmatched.#listing(candidates, LIMITS.nearest)}`]),
                }),
        });
        const message = Array.isReadonlyArrayEmpty(candidates) ? refused : [refused, ...listed].join(', ');
        return Unmatched.make({ subject, query, candidates, message });
    };
    static readonly stated = Schema.Struct(Struct.omit(Unmatched.fields, ['message']))
        .pipe(Schema.decodeTo(Schema.toType(Unmatched), { decode: SchemaGetter.transform(Unmatched.of), encode: SchemaGetter.passthroughSubtype() }))
        .annotate({ description: 'Failed lookup as a host with no Effect states it, decoding to the error with its message derived' });
    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Info';
    static readonly #candidateNames = <A>(candidates: readonly A[], names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): readonly string[] => Array.dedupe(Array.map(candidates, flow(names, Array.headNonEmpty)));
    static readonly matching: {
        <A>(subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): (candidates: Iterable<A>) => Effect.Effect<readonly A[], Unmatched>;
        <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): Effect.Effect<readonly A[], Unmatched>;
    } = Function.dual(4, <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>) => {
        const all = Array.fromIterable(candidates);
        const matched = Option.match(query, { onNone: () => all, onSome: (wanted) => all.filter((candidate) => Array.containsWith(Query.Equivalence)(names(candidate), wanted)) });
        return Option.isNone(query) || Array.isReadonlyArrayNonEmpty(matched) ? Effect.succeed(matched) : Unmatched.of({ subject, query, candidates: Unmatched.#candidateNames(all, names) });
    });
    static readonly single: {
        <A>(subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): (candidates: Iterable<A>) => Effect.Effect<A, Unmatched>;
        <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): Effect.Effect<A, Unmatched>;
    } = Function.dual(4, <A>(candidates: Iterable<A>, subject: string, query: Option.Option<string>, names: (candidate: A) => Array.NonEmptyReadonlyArray<string>) =>
        Unmatched.matching(candidates, subject, query, names).pipe(
            Effect.filterOrFail(Predicate.isTupleOf(1), (matched) => Unmatched.of({ subject: Array.isReadonlyArrayEmpty(matched) ? subject : `single ${subject}`, query, candidates: Unmatched.#candidateNames(matched, names) })),
            Effect.map(Array.headNonEmpty),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Unmatched };
