import { assert, it } from '@effect/vitest';
import { decodeSse } from '@rasm/http/sse/decode';
import { Array, Duration, Effect, Ref, Stream } from 'effect';
import type { Sse } from 'effect/encoding';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'decodeSse emits a multiline event across a split CRLF before failing on the oversized pending event',
    Effect.fnUntraced(function* () {
        const received = yield* Ref.make<readonly Sse.AnyEvent[]>([]);
        const failure = yield* decodeSse(Stream.make('\uFEFFid: 73\r', '\nevent: tick\r\ndata:  A\r\ndata: B\r\n\r\ndata: 123456789'), { maxEventSize: 8 }).pipe(
            Stream.runForEach((event) => Ref.update(received, Array.append(event))),
            Effect.flip,
        );
        assert.deepStrictEqual([failure.reason._tag, failure.reason.maxEventSize, yield* Ref.get(received)], ['EventTooLarge', 8, [{ _tag: 'Event', event: 'tick', id: '73', data: ' A\nB' }]]);
    }),
);

it.effect(
    'decodeSse hands a retry field on and keeps reading the events after it',
    Effect.fnUntraced(function* () {
        const decoded = yield* decodeSse(Stream.make('data: first\n\nretry: 2000\ndata: second\n\n')).pipe(Stream.runCollect);
        assert.deepStrictEqual(
            decoded.map((item) => (item._tag === 'Retry' ? Duration.toMillis(item.duration) : item.data)),
            ['first', 2000, 'second'],
        );
    }),
);
