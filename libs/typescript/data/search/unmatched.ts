import { Format } from '@rasm/format/format';
import { Array, Effect, ErrorReporter, Function, flow, type LogLevel, Option, Predicate, Record, Schema, SchemaGetter, Struct } from 'effect';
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
    static readonly #candidateNames = <A>(candidates: readonly A[], names: (candidate: A) => Array.NonEmptyReadonlyArray<string>): readonly string[] => Array.dedupe(Array.map(candidates, flow(names, Array.headNonEmpty)));
    static readonly of = ({ subject, query = Option.none(), candidates = [] }: { readonly subject: string; readonly query?: Option.Option<string>; readonly candidates?: readonly string[] }) => {
        const refused = Option.match(query, { onNone: () => `No ${subject}`, onSome: (wanted) => `No ${subject} matching ${wanted}` });
        if (Array.isReadonlyArrayEmpty(candidates)) {
            return Unmatched.make({ subject, query, candidates, message: refused });
        }
        if (Option.isNone(query)) {
            return Unmatched.make({ subject, query, candidates, message: `${refused}, candidates: ${Unmatched.#listing(candidates, LIMITS.listed)}` });
        }
        const ranked = Query.rank(query.value, candidates, Array.of);
        if (Array.isReadonlyArrayNonEmpty(ranked)) {
            return Unmatched.make({ subject, query, candidates, message: `${refused}, nearest: ${Unmatched.#listing(ranked, LIMITS.nearest)}` });
        }
        const message = candidates.length > LIMITS.nearest ? refused : `${refused}, candidates: ${Unmatched.#listing(candidates, LIMITS.nearest)}`;
        return Unmatched.make({ subject, query, candidates, message });
    };
    static readonly Stated = Schema.Struct(Struct.omit(Unmatched.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(Unmatched), { decode: SchemaGetter.transform(Unmatched.of), encode: SchemaGetter.passthroughSubtype() }));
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

    override readonly [ErrorReporter.severity]: LogLevel.Severity = 'Info';
    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, ...Record.getSomes({ query: this.query }), candidateCount: this.candidates.length };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Unmatched };
