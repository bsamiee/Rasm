import { Schema, SchemaTransformation, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [MODELS] --------------------------------------------------------------------------

const nonNegativeInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Stripe = Endpoint.make({
    protocol: Scheme.stripe,
    payload: Schema.Struct({
        ...Struct.Record(['id', 'type'], Schema.NonEmptyString),
        object: Schema.Literal('event'),
        api_version: Schema.NullOr(Schema.String),
        created: nonNegativeInt.pipe(Schema.decodeTo(Schema.DateTimeUtcFromMillis, SchemaTransformation.transform({ decode: (seconds) => seconds * 1000, encode: (millis) => Math.floor(millis / 1000) }))),
        pending_webhooks: nonNegativeInt,
        data: Schema.Struct({
            object: Schema.JsonObject,
            previous_attributes: Schema.JsonObject.pipe(Schema.NullOr, Schema.optionalKey),
        }),
        livemode: Schema.Boolean,
        request: Schema.NullOr(Schema.Struct(Struct.Record(['id', 'idempotency_key'], Schema.NullOr(Schema.String)))),
        ...Struct.Record(['account', 'context'], Schema.String.pipe(Schema.NullOr, Schema.optionalKey)),
    }),
    deliveryId: Struct.get('id'),
    eventType: Struct.get('type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stripe };
