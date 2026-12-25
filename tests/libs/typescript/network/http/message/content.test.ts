import { assert, it } from '@effect/vitest';
import { Content } from '@rasm/http/message/content';
import { Effect, Stream } from 'effect';
import { HttpBody } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'Content.bytes returns only the selected in-memory bytes and refuses a streaming body',
    Effect.fnUntraced(function* () {
        const bytes = Uint8Array.fromHex('00ff80fe01').subarray(1, 4);
        const [empty, held, refused] = yield* Effect.all([Content.bytes(HttpBody.empty), Content.bytes(HttpBody.uint8Array(bytes)), Effect.flip(Content.bytes(HttpBody.stream(Stream.make(bytes))))]);
        assert.deepStrictEqual([empty.toHex(), held.toHex(), refused._tag], ['', 'ff80fe', 'IllegalArgumentError']);
    }),
);
