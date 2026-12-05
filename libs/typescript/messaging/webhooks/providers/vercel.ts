import { Schema, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Vercel = Endpoint.make({
    protocol: Scheme.vercel,
    payload: Schema.Struct({
        id: Schema.NonEmptyString,
        type: Schema.NonEmptyString,
        createdAt: Schema.DateTimeUtcFromMillis,
        payload: Schema.JsonObject,
        region: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
    }),
    deliveryId: Struct.get('id'),
    timestamp: Struct.get('createdAt'),
    eventType: Struct.get('type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vercel };
