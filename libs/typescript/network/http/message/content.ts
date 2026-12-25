import { Cause, Effect, Match } from 'effect';
import type { HttpBody } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Content = {
    bytes: (body: HttpBody.HttpBody) =>
        Match.value(body).pipe(
            Match.tag('Uint8Array', (held) => Effect.succeed(held.body)),
            Match.tag('Empty', () => Effect.succeed(new Uint8Array())),
            Match.orElse(({ _tag }) => Effect.fail(new Cause.IllegalArgumentError(`content: ${_tag} body holds no bytes in memory`))),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Content };
