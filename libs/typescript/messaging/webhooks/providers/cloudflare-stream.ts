import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CloudflareStream = Endpoint.make({
    scheme: HeaderScheme.hmac('webhook-signature', { label: 'sig1', timestamp: { entry: 'time' } }),
    payload: Schema.StructWithRest(Schema.Struct({ uid: Schema.NonEmptyString, readyToStream: Schema.Boolean, status: Schema.StructWithRest(Schema.Struct({ state: Schema.String }), [Schema.JsonObject]) }), [Schema.JsonObject]),
    eventType: ({ status }) => status.state,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudflareStream };
