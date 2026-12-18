import { assert, it } from '@effect/vitest';
import { EventSource } from '@rasm/http/event-source';
import { Array, Cause, Effect, Ref, Schedule, Stream } from 'effect';
import type { Sse } from 'effect/encoding';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBSCRIPTION = HttpClientRequest.get('https://events.example/stream');

// --- [OPERATIONS] ----------------------------------------------------------------------

const eventStream = (body: ConstructorParameters<typeof Response>[0]) => new Response(body, { headers: { 'content-type': 'text/event-stream; charset=utf-8' } });

const respondInTurn = Effect.fnUntraced(function* (...responses: readonly Response[]) {
    const requests = yield* Ref.make<readonly HttpClientRequest.HttpClientRequest[]>([]);
    const client = HttpClient.make((request) =>
        requests.pipe(
            Ref.getAndUpdate(Array.append(request)),
            Effect.map(({ length }) => HttpClientResponse.fromWeb(request, responses[length] ?? new Response(null, { status: 204 }))),
        ),
    );
    return { client, requests };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'EventSource.parse emits completed events before an oversized pending event fails the stream',
    Effect.fnUntraced(function* () {
        const received = yield* Ref.make<readonly Sse.AnyEvent[]>([]);
        const failure = yield* EventSource.parse(Stream.make('data: ok\n\ndata: 123456789'), { maxEventSize: 8 }).pipe(
            Stream.runForEach((event) => Ref.update(received, Array.append(event))),
            Effect.flip,
        );
        assert.strictEqual(failure.reason._tag, 'EventTooLarge');
        assert.deepStrictEqual(yield* Ref.get(received), [{ _tag: 'Event', event: 'message', id: undefined, data: 'ok' }]);
    }),
);

it.effect.each([
    { schedule: '1 second', retry: 5000 },
    { schedule: '5 seconds', retry: 1000 },
] as const)(
    'EventSource.stream waits 5 seconds before every reconnection for a schedule of $schedule and a retry field of $retry',
    Effect.fnUntraced(function* ({ schedule, retry }) {
        const { client, requests } = yield* respondInTurn(eventStream(`retry: ${retry}\ndata: first\n\n`), eventStream('data: second\n\n'));
        yield* EventSource.stream(SUBSCRIPTION, Schedule.spaced(schedule)).pipe(Stream.runDrain, Effect.provideService(HttpClient.HttpClient, client), Effect.forkChild);
        const connections = yield* Effect.forEach(['4999 millis', '1 milli', '4999 millis', '1 milli'] as const, (elapsed) => TestClock.adjust(elapsed).pipe(Effect.andThen(Ref.get(requests)), Effect.map(Array.length)));
        assert.deepStrictEqual(connections, [1, 2, 2, 3]);
    }),
);

it.effect(
    'EventSource.stream reconnects with the last received event ID until the server answers 204',
    Effect.fnUntraced(function* () {
        const { client, requests } = yield* respondInTurn(eventStream('id: 10\ndata: first\n\ndata: second\n\n'), eventStream('data: third\n\n'), eventStream('id\ndata: fourth\n\n'));
        const received = yield* EventSource.stream(SUBSCRIPTION, Schedule.forever).pipe(Stream.runCollect, Effect.provideService(HttpClient.HttpClient, client));
        assert.deepStrictEqual(
            received.map(({ id, data }) => [id, data]),
            [
                ['10', 'first'],
                ['10', 'second'],
                ['10', 'third'],
                ['', 'fourth'],
            ],
        );
        assert.deepStrictEqual(
            (yield* Ref.get(requests)).map(({ headers }) => [headers['accept'], headers['last-event-id']]),
            [
                ['text/event-stream', undefined],
                ['text/event-stream', '10'],
                ['text/event-stream', '10'],
                ['text/event-stream', undefined],
            ],
        );
    }),
);

it.effect(
    'EventSource.stream resumes after a connection drops inside an event and discards the partial event',
    Effect.fnUntraced(function* () {
        const dropped = Stream.make('id: 10\ndata: first\n\nid: 11\ndata: par').pipe(Stream.encodeText, Stream.concat(Stream.fail(new Cause.UnknownError('connection reset'))), Stream.toReadableStream());
        const { client, requests } = yield* respondInTurn(eventStream(dropped), eventStream('id: 11\ndata: second\n\n'));
        const received = yield* EventSource.stream(SUBSCRIPTION, Schedule.forever).pipe(Stream.runCollect, Effect.provideService(HttpClient.HttpClient, client));
        assert.deepStrictEqual(
            received.map(({ id, data }) => [id, data]),
            [
                ['10', 'first'],
                ['11', 'second'],
            ],
        );
        assert.deepStrictEqual(
            (yield* Ref.get(requests)).map(({ headers }) => headers['last-event-id']),
            [undefined, '10', '11'],
        );
    }),
);

it.effect(
    'EventSource.stream fails with a transport error once its schedule ends without an event',
    Effect.fnUntraced(function* () {
        const { client, requests } = yield* respondInTurn(eventStream(': keep-alive\n\n'), eventStream(': keep-alive\n\n'), eventStream(': keep-alive\n\n'));
        const failure = yield* EventSource.stream(SUBSCRIPTION, Schedule.recurs(1)).pipe(Stream.runDrain, Effect.provideService(HttpClient.HttpClient, client), Effect.flip);
        assert.strictEqual(failure.reason._tag, 'TransportError');
        assert.strictEqual((yield* Ref.get(requests)).length, 2);
    }),
);

it.effect.each([
    { status: 200, type: 'application/json', expected: 'DecodeError' },
    { status: 201, type: 'text/event-stream', expected: 'StatusCodeError' },
    { status: 500, type: 'text/event-stream', expected: 'StatusCodeError' },
])(
    'EventSource.stream fails on HTTP $status $type without reconnecting',
    Effect.fnUntraced(function* ({ status, type, expected }) {
        const { client, requests } = yield* respondInTurn(new Response('data: first\n\n', { status, headers: { 'content-type': type } }));
        const failure = yield* EventSource.stream(SUBSCRIPTION, Schedule.forever).pipe(Stream.runDrain, Effect.provideService(HttpClient.HttpClient, client), Effect.flip);
        assert.strictEqual(failure.reason._tag, expected);
        assert.strictEqual((yield* Ref.get(requests)).length, 1);
    }),
);
