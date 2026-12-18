import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Egress } from '@rasm/http/policy/egress';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Option, Redacted, Schema } from 'effect';
import { Headers, HttpClient, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { webHandlerClient } from '#/web-handler-client';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const url = 'https://hooks.test/cloudevents';
const token = Redacted.make('ce-token');
const wire = '{"specversion":"1.0","id":"ce-2","source":"https://events.example/orders","type":"com.example.order.shipped","time":"2026-01-01T00:00:00.000Z","data":{"tracking":"TRK-1"}}';
const decodeJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Json));

// --- [OPERATIONS] ----------------------------------------------------------------------

const post = (contentType: string) => HttpClientRequest.post(url, { headers: { authorization: 'Bearer ce-token' } }).pipe(HttpClientRequest.bodyText(wire, contentType));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'reads a structured event under a bearer token and keys the delivery by event id',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token] });
        const { id, event } = yield* receiver.verify(HttpServerRequest.fromClientRequest(post('application/cloudevents+json')));
        assert.strictEqual(id, 'ce-2');
        assertSome(CloudEvents.eventTypeOf(event), 'com.example.order.shipped');
        assert.deepStrictEqual(event.attributes, { specversion: '1.0', id: 'ce-2', source: 'https://events.example/orders', type: 'com.example.order.shipped', time: DateTime.makeUnsafe('2026-01-01T00:00:00.000Z') });
        assertSome(event.data, { tracking: 'TRK-1' });
    }, Effect.provide(layer)),
);

it.effect.each([
    { contentType: 'application/cloudevents+json', status: 204 },
    { contentType: 'application/json', status: 415 },
])(
    'answers $contentType with $status',
    Effect.fnUntraced(function* ({ contentType, status }) {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token] });
        const response = yield* HttpClient.execute(post(contentType)).pipe(Effect.provide(webHandlerClient(receiver.receive(() => Effect.void))));
        assert.strictEqual(response.status, status);
    }, Effect.provide(layer)),
);

it.effect(
    'sends an event in structured JSON mode under a bearer token',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive });
        const request = yield* sender.buildRequest(url, { event: yield* CloudEvents.decode(encoder.encode(wire)) });
        assert.deepStrictEqual([Headers.get(request.headers, 'authorization'), Headers.get(request.headers, 'content-type')], [Option.some('Bearer ce-token'), Option.some('application/cloudevents+json')]);
        assert.deepStrictEqual(yield* decodeJson(yield* HttpServerRequest.fromClientRequest(request).text), yield* decodeJson(wire));
    }, Effect.provide(layer)),
);
