import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pulumi = Endpoint.make({ scheme: HeaderScheme.hmac('pulumi-webhook-signature', { id: { header: 'pulumi-webhook-id' } }), payload: Schema.JsonObject, eventType: (_, headers) => headers['pulumi-webhook-kind'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pulumi };
