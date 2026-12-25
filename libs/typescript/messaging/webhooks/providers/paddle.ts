import { Duration, Schema, Struct } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Paddle = Endpoint.make({
    scheme: HeaderScheme.hmac('paddle-signature', { label: 'h1', separator: ';', timestamp: { entry: 'ts' }, content: { separator: ':' } }),
    payload: Schema.Struct({ ...Struct.Record(['event_id', 'event_type', 'notification_id'], Schema.NonEmptyString), occurred_at: Schema.DateTimeUtcFromString, data: Schema.JsonObject }),
    tolerance: Duration.seconds(5),
    deliveryId: Struct.get('event_id'),
    eventType: Struct.get('event_type'),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paddle };
