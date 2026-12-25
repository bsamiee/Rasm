import { Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const GitLab = Endpoint.make({ scheme: Scheme.standard, payload: Schema.JsonObject, eventType: (_, headers) => headers['x-gitlab-event'] });

// --- [EXPORTS] -------------------------------------------------------------------------

export { GitLab };
