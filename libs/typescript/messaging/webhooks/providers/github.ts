import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const GitHub = Endpoint.make({ scheme: HeaderScheme.hmac('x-hub-signature-256', { label: 'sha256', id: { header: 'x-github-delivery' } }), payload: Schema.JsonObject, maxBodySize: '25 MiB', eventType: (_, headers) => headers['x-github-event'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { GitHub };
