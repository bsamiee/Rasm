import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SseBinding } from '@rasm/cloudevents/bindings/sse';
import { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Array, Effect, Layer, Option, Schedule, Stream } from 'effect';
import { HttpClient, HttpClientRequest, HttpRouter, HttpServerRequest } from 'effect/http';

// --- [FIXTURES] ------------------------------------------------------------------------

const binding = new SseBinding({});
const event = CloudEvent.make({ id: 'evt-17', source: '/orders', type: 'com.example.order', data: Option.some({ sku: 'é' }) });
const events = [event, CloudEvent.make({ id: 'evt-18', source: '/orders', type: 'com.example.order' })];

const serve = HttpRouter.serve(
    HttpRouter.add(
        'GET',
        '/feed',
        binding.response(
            Stream.unwrap(
                HttpServerRequest.HttpServerRequest.useSync(({ headers }) => {
                    const next = Array.findFirstIndex(events, ({ id }) => id === headers['last-event-id']).pipe(Option.match({ onNone: () => 0, onSome: (index) => index + 1 }));
                    return Stream.fromIterable(events.slice(next, next + 1));
                }),
            ),
        ),
    ),
    { disableLogger: true, disableListenLog: true },
).pipe(Layer.build);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reads events from chunks split inside a field and skips comments',
    Effect.fnUntraced(function* () {
        const decoded = yield* binding.decode(Stream.make(': keepalive\n\nid: unrelated\nevent: message\nda', `ta: {"specversion":"1.0","id":"evt-17","source":"/orders","type":"com.example.order","data":{"sku":"é"}}\n`, '\n')).pipe(Stream.runCollect);
        assert.deepStrictEqual(decoded, [event]);
    }),
);

it.effect(
    'fails a stream whose data is no envelope',
    Effect.fnUntraced(function* () {
        const error = yield* binding.decode(Stream.make('event: com.example.order\ndata: {bad\n\n')).pipe(Stream.runCollect, Effect.flip);
        assertInstanceOf(error, CloudEventError);
        assert.deepStrictEqual([error.reason, error.subject], [{ _tag: 'Malformed' }, 'application/cloudevents+json']);
    }),
);

it.effect(
    'answers with one message per event that caches may not store or transform',
    Effect.fnUntraced(function* () {
        yield* serve;
        const response = yield* HttpClient.get('/feed');
        assert.deepStrictEqual([response.headers['content-type'], response.headers['cache-control']], ['text/event-stream; charset=utf-8', 'no-cache, no-transform']);
        const text = yield* response.text;
        assert.match(text, /^id: evt-17\nevent: com\.example\.order\ndata: [^\n]+\n\n$/v);
        assert.deepStrictEqual(yield* binding.decode(Stream.make(text)).pipe(Stream.runCollect), [event]);
    }, Effect.provide(layerTest)),
);

it.live(
    'resumes a dropped subscription after the last event it received',
    Effect.fnUntraced(function* () {
        yield* serve;
        const subscribedEvents = yield* binding.subscribe(HttpClientRequest.get('/feed'), { schedule: Schedule.recurs(1) }).pipe(Stream.take(2), Stream.runCollect);
        assert.deepStrictEqual(subscribedEvents, events);
    }, Effect.provide(layerTest)),
);

it.live(
    'opens a subscription after an event the caller already holds',
    Effect.fnUntraced(function* () {
        yield* serve;
        const subscribedEvents = yield* binding.subscribe(HttpClientRequest.get('/feed'), { lastEventId: event.id }).pipe(Stream.take(1), Stream.runCollect);
        assert.deepStrictEqual(subscribedEvents, events.slice(1));
    }, Effect.provide(layerTest)),
);
