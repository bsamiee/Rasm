import { assert, it } from '@effect/vitest';
import { subscribeEvents } from '@rasm/http/events/subscribe';
import { Array, Cause, Effect, Fiber, Ref, Schedule, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const SUBSCRIPTION = HttpClientRequest.get('https://events.example/stream');

const eventStream = (body: ConstructorParameters<typeof Response>[0]) => new Response(body, { headers: { 'content-type': 'text/event-stream; charset=utf-8' } });

const respondInTurn = Effect.fnUntraced(function* (...responses: readonly Response[]) {
    const requests = yield* Ref.make<readonly HttpClientRequest.HttpClientRequest[]>([]);
    const client = HttpClient.make((request) =>
        requests.pipe(
            Ref.getAndUpdate(Array.append(request)),
            Effect.flatMap(({ length }) => Effect.fromOption(Array.get(responses, length))),
            Effect.orDie,
            Effect.map((response) => HttpClientResponse.fromWeb(request, response)),
        ),
    );
    return { events: (options?: Parameters<typeof subscribeEvents>[1]) => subscribeEvents(SUBSCRIPTION, options).pipe(Stream.provideService(HttpClient.HttpClient, client)), requests: Ref.get(requests) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { schedule: '1 second', retry: 5000 },
    { schedule: '5 seconds', retry: 1000 },
] as const)(
    'subscribeEvents waits 5 seconds before every reconnection for a schedule of $schedule and a retry field of $retry',
    Effect.fnUntraced(function* ({ schedule, retry }) {
        const { events, requests } = yield* respondInTurn(eventStream(`retry: ${retry}\ndata: first\n\n`), eventStream('retry: 99999ms\ndata: second\n\n'), new Response(null, { status: 204 }));
        const reading = yield* events({ schedule: Schedule.spaced(schedule) }).pipe(Stream.runCollect, Effect.forkChild);
        const connections = yield* Effect.forEach(['4999 millis', '1 milli', '4999 millis', '1 milli'] as const, (elapsed) => TestClock.adjust(elapsed).pipe(Effect.andThen(requests), Effect.map(Array.length)));
        assert.deepStrictEqual(connections, [1, 2, 2, 3]);
        assert.deepStrictEqual(
            (yield* Fiber.join(reading)).map(({ data }) => data),
            ['first', 'second'],
        );
    }),
);

it.effect(
    'subscribeEvents reconnects with the last received event ID until the server answers 204',
    Effect.fnUntraced(function* () {
        const { events, requests } = yield* respondInTurn(eventStream('id: 10\ndata: first\n\nid: ignored\u0000id\ndata: second\n\n'), eventStream('data: third\n\n'), eventStream('id\ndata: fourth\n\n'), new Response(null, { status: 204 }));
        const received = yield* Stream.runCollect(events({ schedule: Schedule.forever }));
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
            (yield* requests).map(({ headers }) => [headers['accept'], headers['last-event-id']]),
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
    'subscribeEvents resumes after a connection drops inside an event and discards the partial event',
    Effect.fnUntraced(function* () {
        const dropped = Stream.make('id: 10\ndata: first\n\nid: 11\ndata: par').pipe(Stream.encodeText, Stream.concat(Stream.fail(new Cause.UnknownError('connection reset'))), Stream.toReadableStream());
        const { events, requests } = yield* respondInTurn(eventStream(dropped), eventStream('id: 11\ndata: second\n\n'), new Response(null, { status: 204 }));
        const received = yield* Stream.runCollect(events({ schedule: Schedule.forever }));
        assert.deepStrictEqual(
            received.map(({ id, data }) => [id, data]),
            [
                ['10', 'first'],
                ['11', 'second'],
            ],
        );
        assert.deepStrictEqual(
            (yield* requests).map(({ headers }) => headers['last-event-id']),
            [undefined, '10', '11'],
        );
    }),
);

it.effect(
    'subscribeEvents fails with a transport error once its schedule ends without an event',
    Effect.fnUntraced(function* () {
        const { events, requests } = yield* respondInTurn(eventStream(': keep-alive\n\n'), eventStream(': still waiting\n\n'));
        const failure = yield* events({ schedule: Schedule.recurs(1) }).pipe(Stream.runDrain, Effect.flip);
        assert.strictEqual(failure.reason._tag, 'TransportError');
        assert.strictEqual((yield* requests).length, 2);
    }),
);

it.effect.each([
    { status: 200, type: 'application/json', expected: 'DecodeError' },
    { status: 201, type: 'text/event-stream', expected: 'StatusCodeError' },
    { status: 500, type: 'text/event-stream', expected: 'StatusCodeError' },
])(
    'subscribeEvents fails on HTTP $status $type without reconnecting',
    Effect.fnUntraced(function* ({ status, type, expected }) {
        const { events, requests } = yield* respondInTurn(new Response('data: first\n\n', { status, headers: { 'content-type': type } }));
        const failure = yield* events({ schedule: Schedule.forever }).pipe(Stream.runDrain, Effect.flip);
        assert.strictEqual(failure.reason._tag, expected);
        assert.strictEqual((yield* requests).length, 1);
    }),
);

it.effect(
    'subscribeEvents resumes a stream after the event an earlier process received, and reconnects after 500 milliseconds by default',
    Effect.fnUntraced(function* () {
        const { events, requests } = yield* respondInTurn(eventStream('data: first\n\n'), new Response(null, { status: 204 }));
        const reading = yield* events({ lastEventId: '41' }).pipe(Stream.runCollect, Effect.forkChild);
        const connections = yield* Effect.forEach(['499 millis', '1 milli'] as const, (elapsed) => TestClock.adjust(elapsed).pipe(Effect.andThen(requests), Effect.map(Array.length)));
        assert.deepStrictEqual(connections, [1, 2]);
        assert.deepStrictEqual(
            (yield* Fiber.join(reading)).map(({ id, data }) => [id, data]),
            [['41', 'first']],
        );
        assert.deepStrictEqual(
            (yield* requests).map(({ headers }) => headers['last-event-id']),
            ['41', '41'],
        );
    }),
);
