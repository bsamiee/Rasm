import { Cause, Effect, Match } from 'effect';
import type { HttpBody } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bodyBytes = Match.type<HttpBody.HttpBody>().pipe(
    Match.tag('Uint8Array', ({ body }) => Effect.succeed(body)),
    Match.tag('Empty', () => Effect.succeed(new Uint8Array())),
    Match.orElse(({ _tag }) => Effect.fail(new Cause.IllegalArgumentError(`${_tag} body holds no bytes in memory`))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bodyBytes };
