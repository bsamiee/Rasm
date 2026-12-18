import { assert, it } from '@effect/vitest';
import { Content } from '@rasm/http/message/content';
import { Effect, Stream } from 'effect';
import { HttpBody } from 'effect/http';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'Content.bytes refuses a Stream body',
    Effect.fnUntraced(function* () {
        const refused = yield* Effect.flip(Content.bytes(HttpBody.stream(Stream.empty)));
        assert.strictEqual(refused._tag, 'IllegalArgumentError');
    }),
);
