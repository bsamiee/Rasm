import { Schema } from 'effect';
import { Base64 } from 'effect/encoding';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Shopify = Endpoint.make({ scheme: Scheme.hmac('x-shopify-hmac-sha256', { encoding: Base64, id: { header: 'x-shopify-webhook-id' } }), payload: Schema.JsonObject, eventType: (_, headers) => headers['x-shopify-topic'], deliveryId: (_, headers) => headers['x-shopify-webhook-id'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shopify };
