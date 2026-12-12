import { assert, it } from '@effect/vitest';
import { EventSource } from '@rasm/http/event-source';
import { Array, Effect, Fiber, Match, Number, Ref, Schedule, Stream } from 'effect';
import type { Sse } from 'effect/encoding';
import { FetchHttpClient, HttpClientRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sseResponse = (body: string) => new Response(body, { headers: { 'content-type': 'text/event-stream; charset=utf-8' } });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'EventSource.parse emits completed events before reporting an oversized pending event',
    Effect.fnUntraced(function* () {
        const received = yield* Ref.make<readonly Sse.AnyEvent[]>([]);
        const failure = yield* EventSource.parse(Stream.make('data: ok\n\ndata: 123456789'), { maxEventSize: 8 }).pipe(
            Stream.runForEach((event) => Ref.update(received, Array.append(event))),
            Effect.flip,
        );
        assert.deepStrictEqual(yield* Ref.get(received), [{ _tag: 'Event', event: 'message', id: undefined, data: 'ok' }]);
        assert.strictEqual(failure.reason._tag, 'EventTooLarge');
        assert.strictEqual(failure.reason.maxEventSize, 8);
    }),
);

it.effect.each([
    { name: 'server retry delay', schedule: '1 second', retry: 5000 },
    { name: 'schedule delay', schedule: '5 seconds', retry: 1000 },
] as const)(
    'EventSource.stream honors the greater $name, retains Last-Event-ID, and stops on 204',
    Effect.fnUntraced(function* ({ schedule, retry }) {
        const seen = yield* Ref.make<readonly { readonly accept: string | null; readonly lastEventId: string | null }[]>([]);
        const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
        const fiber = yield* Effect.forkChild(
            EventSource.stream(HttpClientRequest.get('https://events.example/stream'), Schedule.spaced(schedule).pipe(Schedule.upTo({ times: 5 }))).pipe(
                Stream.runCollect,
                Effect.provideService(FetchHttpClient.Fetch, (input, init) => {
                    const request = new Request(input, init);
                    return seen.pipe(
                        Ref.updateAndGet(
                            Array.append({
                                accept: request.headers.get('accept'),
                                lastEventId: request.headers.get('last-event-id'),
                            }),
                        ),
                        Effect.map(({ length }) =>
                            Match.value(length).pipe(
                                Match.when(1, () => sseResponse(`retry: ${retry}\nid: 10\ndata: first\n\ndata: second\n\n`)),
                                Match.when(2, () => sseResponse('id: 11\ndata: third\n\n')),
                                Match.orElse(() => new Response(null, { status: 204 })),
                            ),
                        ),
                        runPromise,
                    );
                }),
                Effect.provide(FetchHttpClient.layer),
            ),
        );

        yield* TestClock.adjust('4 seconds');
        assert.strictEqual((yield* Ref.get(seen)).length, 1);

        yield* TestClock.adjust('1 second');
        assert.strictEqual((yield* Ref.get(seen)).length, 2);

        yield* TestClock.adjust('5 seconds');
        const received = yield* Fiber.join(fiber);

        assert.deepStrictEqual(yield* Ref.get(seen), [
            { accept: 'text/event-stream', lastEventId: null },
            { accept: 'text/event-stream', lastEventId: '10' },
            { accept: 'text/event-stream', lastEventId: '11' },
        ]);
        assert.deepStrictEqual(
            received.map(({ id, data }) => ({ id, data })),
            [
                { id: '10', data: 'first' },
                { id: '10', data: 'second' },
                { id: '11', data: 'third' },
            ],
        );
    }),
);

it.effect.each([
    { status: 200, type: 'application/json', expected: 'DecodeError' },
    { status: 500, type: 'text/event-stream', expected: 'StatusCodeError' },
])(
    'EventSource.stream rejects HTTP $status $type without retrying',
    Effect.fnUntraced(function* ({ status, type, expected }) {
        const calls = yield* Ref.make(0);
        const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
        const failure = yield* EventSource.stream(HttpClientRequest.get('https://events.example/stream'), Schedule.recurs(3)).pipe(
            Stream.runCollect,
            Effect.provideService(FetchHttpClient.Fetch, () => calls.pipe(Ref.update(Number.increment), Effect.as(new Response('unavailable', { status, headers: { 'content-type': type } })), runPromise)),
            Effect.provide(FetchHttpClient.layer),
            Effect.flip,
        );
        assert.strictEqual(failure._tag, 'HttpClientError');
        assert.strictEqual(failure.reason._tag, expected);
        assert.strictEqual(yield* Ref.get(calls), 1);
    }),
);
