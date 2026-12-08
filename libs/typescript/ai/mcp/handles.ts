import { Duration, Schema } from 'effect';
import { HttpApi, HttpApiEndpoint, HttpApiError, HttpApiGroup } from 'effect/http-api';

// --- [MODELS] --------------------------------------------------------------------------

class Binding extends Schema.Opaque<Binding>()(Schema.Struct({ handle: Schema.String })) {}
class Row extends Schema.Opaque<Row>()(Schema.Struct({ key: Schema.String, text: Schema.String })) {}
class Notice extends Schema.Opaque<Notice>()(
    Schema.Struct({
        sequence: Schema.Natural,
        event: Schema.Json,
        push: Schema.Boolean,
        wake: Schema.Boolean,
        key: Schema.OptionFromOptionalKey(Row.fields.key),
    }),
) {}
class Rows extends Schema.Opaque<Rows>()(Schema.Struct({ revision: Schema.Natural, items: Schema.Array(Row) })) {}
class PollResult extends Schema.Opaque<PollResult>()(Schema.Struct({ notices: Schema.Array(Notice), rows: Rows })) {}

class HandlesApi extends HttpApi.make('handles').add(
    HttpApiGroup.make('handles', { topLevel: true }).add(
        HttpApiEndpoint.post('bind', '/handles', { success: Binding }),
        HttpApiEndpoint.get('poll', '/handles/:handle/notices', {
            params: Binding.fields,
            query: { after: Notice.fields.sequence, rows: Rows.fields.revision, idle: Schema.Boolean, wait: Schema.DurationFromMillis.check(Schema.makeIsGreaterThan({ order: Duration.Order })(Duration.zero)) },
            success: PollResult,
            error: HttpApiError.NotFoundNoContent,
        }),
        HttpApiEndpoint.post('press', '/handles/:handle/rows/:key', { params: { ...Binding.fields, key: Row.fields.key }, error: [HttpApiError.NotFoundNoContent, HttpApiError.ServiceUnavailableNoContent] }),
        HttpApiEndpoint.delete('release', '/handles/:handle', { params: Binding.fields, error: HttpApiError.NotFoundNoContent }),
    ),
) {
    static readonly Binding = Binding;
    static readonly Row = Row;
    static readonly Notice = Notice;
    static readonly Rows = Rows;
    static readonly PollResult = PollResult;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HandlesApi };
