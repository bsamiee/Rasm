import { Schema, Struct, Tuple } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [TYPES] ---------------------------------------------------------------------------

const optionalString = Schema.String.pipe(Schema.NullOr, Schema.optionalKey);
const Request = Schema.Struct(Struct.Record(['id', 'idempotency_key'], Schema.NullOr(Schema.String)));

const Payload = Schema.Union([
    Schema.Struct({
        object: Schema.Literal('event'),
        api_version: Schema.NullOr(Schema.String),
        created: HeaderScheme.EpochSeconds,
        pending_webhooks: Schema.Natural,
        data: Schema.Struct({ object: Schema.JsonObject, previous_attributes: Schema.JsonObject.pipe(Schema.NullOr, Schema.optionalKey) }),
        request: Schema.NullOr(Request),
        account: optionalString,
    }),
    Schema.Struct({
        object: Schema.Literal('v2.core.event'),
        created: Schema.DateTimeUtcFromString,
        snapshot_event: optionalString,
        reason: Schema.Struct({ type: Schema.NonEmptyString, request: Request.pipe(Schema.NullOr, Schema.optionalKey) }).pipe(Schema.NullOr, Schema.optionalKey),
        related_object: Schema.Struct(Struct.Record(['id', 'type', 'url'], Schema.String)).pipe(Schema.NullOr, Schema.optionalKey),
    }),
])
    .mapMembers(Tuple.map(Schema.fieldsAssign({ ...Struct.Record(['id', 'type'], Schema.NonEmptyString), livemode: Schema.Boolean, context: optionalString })))
    .pipe(Schema.toTaggedUnion('object'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Stripe = Endpoint.make({ scheme: HeaderScheme.hmac('stripe-signature', { label: 'v1', timestamp: { entry: 't' } }), payload: Payload, deliveryId: Struct.get('id'), eventType: Struct.get('type') });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stripe };
