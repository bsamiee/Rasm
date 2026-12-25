import { assert, it } from '@effect/vitest';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Effect, MutableRef, Stream } from 'effect';
import { HttpBody } from 'effect/http';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { kind: 'no body', body: HttpBody.empty, hex: '' },
    { kind: 'part of a larger buffer', body: HttpBody.uint8Array(Uint8Array.fromHex('00ff80fe01').subarray(1, 4)), hex: 'ff80fe' },
    { kind: 'text beyond ASCII', body: HttpBody.text('é🌞'), hex: 'c3a9f09f8c9e' },
])(
    'reads the bytes a request with $kind sends',
    Effect.fnUntraced(function* ({ body, hex }) {
        assert.strictEqual((yield* bodyBytes(body)).toHex(), hex);
    }),
);

it.effect.each([
    { kind: 'a raw body', body: HttpBody.raw('text') },
    { kind: 'a form whose boundary is drawn as it is sent', body: HttpBody.formData(new FormData()) },
])(
    'refuses $kind, whose bytes are not settled yet',
    Effect.fnUntraced(function* ({ body }) {
        assert.strictEqual((yield* Effect.flip(bodyBytes(body)))._tag, 'IllegalArgumentError');
    }),
);

it.effect(
    'refuses a streaming body without reading it, so that it can still be sent',
    Effect.fnUntraced(function* () {
        const isRead = MutableRef.make(false);
        const chunks = Stream.sync(() => {
            MutableRef.set(isRead, true);
            return new Uint8Array(1);
        });
        const refused = yield* chunks.pipe(HttpBody.stream, bodyBytes, Effect.flip);
        assert.deepStrictEqual([refused._tag, MutableRef.get(isRead)], ['IllegalArgumentError', false]);
    }),
);
