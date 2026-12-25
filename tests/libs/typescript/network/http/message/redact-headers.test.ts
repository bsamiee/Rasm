import { assert, it } from '@effect/vitest';
import { redactHeaders } from '@rasm/http/message/redact-headers';
import { Effect, Redacted } from 'effect';
import { Headers } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'redactHeaders hides the headers it names beside the ones hidden already',
    Effect.fnUntraced(
        function* () {
            const names = yield* Headers.CurrentRedactedNames;
            const shown = Headers.redact(Headers.fromInput({ authorization: 'Bearer a', 'X-Hub-Secret': 'b', 'x-hub-token': 'c', accept: 'text/html' }), names);
            assert.deepStrictEqual(
                Object.keys(shown).filter((name) => !Redacted.isRedacted(shown[name])),
                ['accept'],
            );
        },
        Effect.provide(redactHeaders(['x-hub-secret', /token$/v])),
    ),
);
