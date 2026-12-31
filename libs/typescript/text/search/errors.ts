import { ReasonError } from '@rasm/errors/reason';
import { Format } from '@rasm/intl/format';
import { Effect, Function, Schema, SchemaGetter, Struct } from 'effect';
import { SearchMatcher } from '#/matcher';

// --- [VALUES] --------------------------------------------------------------------------

const LIMITS = { nearest: 8, candidates: 100 } as const;

const english = new Format({ locales: 'en' });

// --- [TYPES] ---------------------------------------------------------------------------

class SearchError extends ReasonError.tagged<SearchError>()(
    'SearchError',
    { Missing: {}, Ambiguous: {} },
    {
        severity: { Missing: 'Info', Ambiguous: 'Info' },
        fields: { query: Schema.optional(Schema.String), candidates: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))), limits: Schema.optional(Schema.Struct({ nearest: Schema.optional(Schema.Natural), candidates: Schema.optional(Schema.Natural) })) },
    },
) {
    static readonly Json = Schema.Struct(Struct.omit(SearchError.fields, ['message'])).pipe(Schema.decodeTo(Schema.toType(SearchError), { decode: SchemaGetter.transform(({ reason, subject, cause, ...fields }) => SearchError.of(reason, subject, cause, fields)), encode: SchemaGetter.passthroughSubtype() }));

    static override readonly format = ({ _tag }: SearchError['reason'], subject: string, { query = '', candidates = [], limits }: Partial<Pick<SearchError, 'query' | 'candidates' | 'limits'>> = {}) => {
        const trimmedQuery = query.trim();
        const headline = `${{ Missing: 'No', Ambiguous: 'Multiple' }[_tag]} ${subject}${trimmedQuery && ` matching ${trimmedQuery}`}`;
        const nearMatches = trimmedQuery === '' ? [] : nearestTo(candidates, trimmedQuery).map(Struct.get('item'));
        const [kind, names] = nearMatches.length === 0 ? (['candidates', candidates] as const) : (['nearest', nearMatches] as const);
        const limit = limits?.[kind] ?? LIMITS[kind];
        const remainder = names.length > limit ? [english.count(names.length - limit, { other: 'more' })] : [];
        const isFar = trimmedQuery !== '' && nearMatches.length === 0 && candidates.length > (limits?.nearest ?? LIMITS.nearest);
        const listing = isFar ? `none of ${english.count(candidates.length, { other: 'candidates' })} is near` : `${kind}: ${english.list([...names.slice(0, limit), ...remainder])}`;
        return candidates.length === 0 ? headline : `${headline}, ${listing}`;
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nearestTo = SearchMatcher.default.rank({ fields: { candidate: { value: Function.identity<string> } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SearchError };
