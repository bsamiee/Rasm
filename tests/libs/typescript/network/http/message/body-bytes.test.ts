import { assert, it } from '@effect/vitest';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Effect, Stream } from 'effect';
import { HttpBody } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'bodyBytes returns only the selected in-memory bytes and refuses a streaming body',
    Effect.fnUntraced(function* () {
        const bytes = Uint8Array.fromHex('00ff80fe01').subarray(1, 4);
        const [empty, bodyContent, refused] = yield* Effect.all([bodyBytes(HttpBody.empty), bodyBytes(HttpBody.uint8Array(bytes)), Stream.make(bytes).pipe(HttpBody.stream, bodyBytes, Effect.flip)]);
        assert.deepStrictEqual([empty.toHex(), bodyContent.toHex(), refused._tag], ['', 'ff80fe', 'IllegalArgumentError']);
    }),
);
