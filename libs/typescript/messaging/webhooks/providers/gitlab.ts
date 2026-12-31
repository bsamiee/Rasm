import { Redacted, Schema } from 'effect';
import { Endpoint } from '#/endpoint';
import { HeaderScheme } from '#/signing/header-scheme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSigningToken = (secret: Redacted.Redacted<string>) => Redacted.value(secret).startsWith('whsec_');

// --- [COMPOSITION] ---------------------------------------------------------------------

const GitLab = Endpoint.make({
    scheme: HeaderScheme.firstOf({ scheme: HeaderScheme.standard, accepts: isSigningToken }, { scheme: HeaderScheme.token('x-gitlab-token', { id: { header: 'x-gitlab-event-uuid' } }), accepts: (secret) => !isSigningToken(secret) }),
    payload: Schema.JsonObject,
    maxBodySize: '25 MiB',
    eventType: (_, headers) => headers['x-gitlab-event'],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { GitLab };
