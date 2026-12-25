import { ReasonError } from '@rasm/errors/reason';
import { Format } from '@rasm/format/format';
import { Effect, Function, Schema, SchemaGetter, Struct } from 'effect';
import { SearchMatcher } from '#/matcher';

// --- [VALUES] --------------------------------------------------------------------------

const LIMITS = { nearest: 8, candidates: 100 } as const;
const english = new Format({ locales: 'en' });
const nearestTo = SearchMatcher.default.rank({ fields: { candidate: { value: Function.identity<string> } } });

// --- [TYPES] ---------------------------------------------------------------------------

class SearchError extends ReasonError.tagged<SearchError>()(
    'SearchError',
    { Missing: {}, Ambiguous: {} },
    {
        severity: { Missing: 'Info', Ambiguous: 'Info' },
        fields: { query: Schema.optional(Schema.String), candidates: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))), limits: Schema.optional(Schema.Struct({ nearest: Schema.optional(Schema.Natural), candidates: Schema.optional(Schema.Natural) })) },
    },
) {
    static override readonly format = ({ _tag }: SearchError['reason'], subject: string, _describe: unknown, { query = '', candidates = [], limits }: Partial<Pick<SearchError, 'query' | 'candidates' | 'limits'>> = {}) => {
        const wanted = query.trim();
        const refused = `${{ Missing: 'No', Ambiguous: 'Multiple' }[_tag]} ${subject}${wanted && ` matching ${wanted}`}`;
        const near = wanted === '' ? [] : nearestTo(candidates, wanted).map(Struct.get('item'));
        const [kind, listed] = near.length === 0 ? (['candidates', candidates] as const) : (['nearest', near] as const);
        const limit = limits?.[kind] ?? LIMITS[kind];
        const unlisted = listed.length > limit ? [english.count(listed.length - limit, { other: 'more' })] : [];
        const isFar = wanted !== '' && near.length === 0 && candidates.length > (limits?.nearest ?? LIMITS.nearest);
        const listing = isFar ? `none of ${english.count(candidates.length, { other: 'candidates' })} is near` : `${kind}: ${english.list([...listed.slice(0, limit), ...unlisted])}`;
        return candidates.length === 0 ? refused : `${refused}, ${listing}`;
    };

    static readonly Json = Schema.Struct(Struct.omit(SearchError.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(SearchError), { decode: SchemaGetter.transform(({ reason, subject, cause, ...fields }) => SearchError.of(reason, subject, cause, fields)), encode: SchemaGetter.passthroughSubtype() }));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchError };
