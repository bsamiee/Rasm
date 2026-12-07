import { Format } from '@rasm/format/format';
import { Array, Effect, ErrorReporter, flow, Option, Record, Schema, SchemaGetter, String, Struct } from 'effect';
import { Query } from '#/query';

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
                        Option.map((text) => Query.default.index(all, Array.of).rank(text)),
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

    static readonly single = <A>(candidates: Iterable<A>, { subject, query = Option.none(), names }: Pick<Unmatched, 'subject'> & Partial<Pick<Unmatched, 'query'>> & { readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string> }) => {
        const all = Array.fromIterable(candidates);
        const matched = Option.match(query, { onNone: () => all, onSome: (wanted) => all.filter(flow(names, Array.containsWith(Query.default.equivalence)(wanted))) });
        return Effect.fromOption(
            Option.filter(Array.head(matched), () => matched.length === 1),
            () => Unmatched.of({ query, ...Array.match(matched, { onEmpty: () => ({ subject, candidates: Array.dedupe(all.map(flow(names, Array.headNonEmpty))) }), onNonEmpty: (found) => ({ subject: `single ${subject}`, candidates: found.map(flow(names, Array.headNonEmpty)) }) }) }),
        );
    };

    // --- [REPORTING]

    override get [ErrorReporter.attributes]() {
        return { subject: this.subject, ...Record.getSomes({ query: this.query }), candidateCount: this.candidates.length };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Unmatched };
