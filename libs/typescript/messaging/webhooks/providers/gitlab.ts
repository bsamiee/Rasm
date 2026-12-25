import { Redacted, Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { Scheme } from '#/signing/scheme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const isSigningToken = (secret: Redacted.Redacted<string>) => Redacted.value(secret).startsWith('whsec_');

const GitLab = Endpoint.make({
    scheme: Scheme.firstOf({ scheme: Scheme.standard, holds: isSigningToken }, { scheme: Scheme.token('x-gitlab-token', { id: { header: 'x-gitlab-event-uuid' } }), holds: (secret) => !isSigningToken(secret) }),
    payload: Schema.JsonObject,
    maxBodySize: '25 MiB',
    eventType: (_, headers) => headers['x-gitlab-event'],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { GitLab };
