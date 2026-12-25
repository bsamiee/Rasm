import { Function, Schema, Struct, Tuple } from 'effect';
import { HttpServerResponse } from 'effect/http';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [TYPES] ---------------------------------------------------------------------------

const Payload = Schema.Union([
    Schema.Struct({ type: Schema.Literal('url_verification'), challenge: Schema.NonEmptyString }),
    Schema.Struct({
        type: Schema.Literal('event_callback'),
        api_app_id: Schema.String,
        event_id: Schema.NonEmptyString,
        event_time: HeaderScheme.EpochSeconds,
        event: Schema.StructWithRest(Schema.Struct({ type: Schema.NonEmptyString }), [Schema.JsonObject]),
        event_context: Schema.optionalKey(Schema.String),
        is_ext_shared_channel: Schema.optionalKey(Schema.Boolean),
        ...Struct.Record(['team_id', 'enterprise_id', 'context_team_id', 'context_enterprise_id'], Schema.String.pipe(Schema.NullOr, Schema.optionalKey)),
        authorizations: Schema.JsonObject.pipe(Schema.Array, Schema.optionalKey),
    }),
    Schema.Struct({ type: Schema.Literal('app_rate_limited'), ...Struct.Record(['team_id', 'api_app_id'], Schema.String), minute_rate_limited: HeaderScheme.EpochSeconds }),
])
    .mapMembers(Tuple.map(Schema.fieldsAssign({ token: Schema.String })))
    .pipe(Schema.toTaggedUnion('type'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Slack = Endpoint.make({
    scheme: HeaderScheme.hmac('x-slack-signature', { label: 'v0', timestamp: { header: 'x-slack-request-timestamp' }, content: { separator: ':', prefix: 'v0' } }),
    payload: Payload,
    deliveryId: Payload.matchOrElse({ event_callback: Struct.get('event_id') }, Function.constUndefined),
    eventType: Payload.matchOrElse({ event_callback: ({ event }) => event.type }, ({ type }) => type),
    handshake: Payload.matchOrElse({ url_verification: ({ challenge }) => HttpServerResponse.jsonUnsafe({ challenge }) }, Function.constUndefined),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Slack };
