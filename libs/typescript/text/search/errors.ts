import { ReasonError } from '@rasm/errors/reason';
import { Format } from '@rasm/format/format';
import { Array, Effect, Function, Option, Schema, SchemaGetter, String, Struct } from 'effect';
import { SearchMatcher } from '#/matcher';

// --- [VALUES] --------------------------------------------------------------------------

const LIMITS = { nearest: 8, candidates: 100 } as const;
const english = new Format({ locales: 'en' });
const nearestTo = SearchMatcher.default.rank({ fields: { candidate: { value: Function.identity<string> } } });

// --- [TYPES] ---------------------------------------------------------------------------

class SearchError extends ReasonError.tagged<SearchError>()('SearchError', { Missing: {}, Ambiguous: {} }, { severity: { Missing: 'Info', Ambiguous: 'Info' }, fields: { query: Schema.optional(Schema.String), candidates: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))) } }) {
    static override readonly format = ({ _tag }: SearchError['reason'], subject: string, _describe: unknown, { query = '', candidates = [] }: Partial<Pick<SearchError, 'query' | 'candidates'>> = {}) => {
        const wanted = Option.liftPredicate(query.trim(), String.isNonEmpty);
        const refused = `${{ Missing: 'No', Ambiguous: 'Multiple' }[_tag]} ${subject}${Option.match(wanted, { onNone: () => '', onSome: (text) => ` matching ${text}` })}`;
        const nearest = Option.match(wanted, { onNone: Array.empty<string>, onSome: (text) => nearestTo(candidates, text).map(Struct.get('item')) });
        const listing = (items: readonly string[], limit: number) => english.list([...items.slice(0, limit), ...(items.length > limit ? [english.count(items.length - limit, { other: 'more' })] : [])]);
        return Array.match(candidates, {
            onEmpty: () => refused,
            onNonEmpty: (all) =>
                Array.match(nearest, {
                    onNonEmpty: (near) => `${refused}, nearest: ${listing(near, LIMITS.nearest)}`,
                    onEmpty: () => (Option.isSome(wanted) && all.length > LIMITS.nearest ? `${refused}, none of ${english.count(all.length, { other: 'candidates' })} is near` : `${refused}, candidates: ${listing(all, LIMITS.candidates)}`),
                }),
        });
    };

    static readonly Json = Schema.Struct(Struct.omit(SearchError.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(SearchError), { decode: SchemaGetter.transform(({ reason, subject, cause, ...fields }) => SearchError.of(reason, subject, cause, fields)), encode: SchemaGetter.passthroughSubtype() }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchError };
