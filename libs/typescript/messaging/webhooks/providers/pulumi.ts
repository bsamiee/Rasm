import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pulumi = Endpoint.make({ scheme: Scheme.hmac('pulumi-webhook-signature', { id: { header: 'pulumi-webhook-id' } }), payload: Schema.JsonObject, eventType: (_, headers) => headers['pulumi-webhook-kind'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pulumi };
