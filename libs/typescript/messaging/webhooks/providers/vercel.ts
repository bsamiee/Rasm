import { Schema, Struct } from 'effect';
import { Mac } from 'effect/crypto';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Vercel = Endpoint.make({
    scheme: HeaderScheme.hmac('x-vercel-signature', { algorithm: Mac.hmacSha1 }),
    payload: Schema.Struct({ id: Schema.NonEmptyString, type: Schema.NonEmptyString, createdAt: Schema.DateTimeUtcFromMillis, payload: Schema.JsonObject, region: Schema.String.pipe(Schema.NullOr, Schema.optionalKey) }),
    deliveryId: Struct.get('id'),
    timestamp: Struct.get('createdAt'),
    eventType: Struct.get('type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vercel };
