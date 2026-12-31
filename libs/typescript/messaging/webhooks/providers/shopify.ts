import { Array, Schema } from 'effect';
import { Base64 } from 'effect/encoding';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const signedUnder = (prefix: string) => ({ scheme: HeaderScheme.hmac(`${prefix}-hmac-sha256`, { encoding: Base64, id: { header: `${prefix}-webhook-id` } }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Shopify = Endpoint.make({ scheme: HeaderScheme.firstOf(signedUnder('x-shopify'), signedUnder('shopify')), payload: Schema.JsonObject, eventType: (_, headers) => headers['x-shopify-topic'] ?? [headers['shopify-topic'], headers['shopify-action']].flatMap(Array.fromNullishOr).join('/') });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shopify };
