import { layer as crypto } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Scheme } from '@rasm/webhooks/scheme';
import { TailscaleEvent } from '@rasm/webhooks/tailscale';
import { Webhook } from '@rasm/webhooks/webhook';
import { Array, Effect, Exit, Fiber, Function, Layer, Option, Queue, Record, Redacted, Ref, Result, Schedule, Schema, type Scope } from 'effect';
import { FetchHttpClient, Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpEffect, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { PersistedQueue } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { encoder, invalidUtf8Json, makeWebhook, standard, tolerance, vectors } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const url = 'https://hooks.test/sender';
const digest = /^[0-9a-f]{64}$/u;
const node = { nodeID: 'nFJw3SRKTM59', deviceName: 'alice-workstation1.yak-bebop.ts.net', managedBy: 'alice@example.com', actor: 'alice@example.com', url: 'https://console.tailscale.com/admin/machines/100.12.345.67' };
const envelope = { timestamp: '2022-09-21T13:59:02.949217-04:00', version: 1, tailnet: 'example.com', message: 'Documented event' };
const samples = {
    Other: [
        { ...envelope, type: 'test', data: null },
        { ...envelope, type: 'webhookUpdated' },
        { ...envelope, type: 'nodeCreated', data: { nodeID: node.nodeID } },
    ],
    Node: [
        { ...envelope, type: 'nodeCreated', data: node },
        { ...envelope, type: 'nodeDeleted', data: node },
    ],
    KeyExpiry: [{ ...envelope, type: 'nodeKeyExpired', data: { ...node, actor: 'expiring-node-key-marker', expiration: '2022-11-08T18:44:46.979292Z' } }],
    Policy: [{ ...envelope, type: 'policyUpdate', data: { newPolicy: '{}', oldPolicy: '{}', url: 'https://console.tailscale.com/admin/acls', actor: 'admin@example.com' } }],
    Role: [{ ...envelope, type: 'userRoleUpdated', data: { user: 'alice@example.com', url: 'https://console.tailscale.com/admin/users', actor: 'admin@example.com', oldRoles: ['Member'], newRoles: ['Member', 'IT admin'] } }],
};

// --- [MODELS] --------------------------------------------------------------------------

const Counted = Schema.Struct({ count: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const queues = Effect.provide(Layer.merge(crypto, Layer.provide(PersistedQueue.layer, PersistedQueue.layerStoreMemory)));
const post = (headers: Headers.Headers, body: Uint8Array) =>
    HttpClientRequest.post(url, { headers }).pipe(
        HttpClientRequest.bodyUint8Array(body, 'application/json'),
        HttpClient.execute,
        Effect.map(({ status }) => status),
    );
const transport = <E>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, HttpServerRequest.HttpServerRequest | Scope.Scope>) => {
    const fetching = Effect.map(Effect.context<never>(), (context) => {
        const served = HttpEffect.toWebHandlerWith<never, HttpServerRequest.HttpServerRequest | Scope.Scope>(context)(app);
        return (...request: Parameters<typeof fetch>) => served(new Request(...request));
    });
    return Layer.provide(FetchHttpClient.layer, Layer.effect(FetchHttpClient.Fetch, fetching));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { status: 299, early: 1, attempts: 1, delivered: true, timestamps: ['0'] },
    { status: 300, early: 1, attempts: 1, delivered: false, timestamps: ['0'] },
    { status: 404, early: 1, attempts: 1, delivered: false, timestamps: ['0'] },
    { status: 429, early: 2, attempts: 3, delivered: false, timestamps: ['0', '120', '240'] },
    { status: 503, early: 2, attempts: 3, delivered: false, timestamps: ['0', '120', '240'] },
])(
    'sends a delivery answered $status $attempts times with fresh timestamps after its retry-after delays, delivered: $delivered',
    Effect.fnUntraced(function* ({ status, early, attempts, delivered, timestamps }) {
        const [webhook, seen] = yield* Effect.all([makeWebhook(Scheme.standard, standard.secret), Ref.make(Array.empty<string>())]);
        const endpoint = Effect.gen(function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const delivery = yield* webhook.verify(incoming.headers, new Uint8Array(yield* incoming.arrayBuffer));
            assert.deepStrictEqual(delivery, { id: standard.id, event: { test: 1 } });
            yield* Ref.update(seen, Array.append(Option.getOrElse(Headers.get(incoming.headers, 'webhook-timestamp'), () => '')));
            return HttpServerResponse.empty({ status, headers: { location: url, 'retry-after': '120' } });
        });
        const retryPolicy: Schedule.Schedule<number, HttpClientError.HttpClientError> = Schedule.recurs(2).pipe(Schedule.while(HttpClient.retryAfterAtMost('5 minutes')));
        const sending = yield* webhook.deliver(url, { id: standard.id, event: { test: 1 } }, retryPolicy).pipe(Effect.exit, Effect.provide(transport(endpoint)), Effect.forkChild);
        yield* TestClock.adjust('239 seconds');
        const before = (yield* Ref.get(seen)).length;
        yield* TestClock.adjust('1 second');
        const recorded = yield* Ref.get(seen);
        assert.deepStrictEqual([Exit.isSuccess(yield* Fiber.join(sending)), before, recorded.length, recorded], [delivered, early, attempts, timestamps]);
    }, Effect.provide(crypto)),
);
it.effect(
    'decodes Tailscale event variants to their cases, delivers a batch to a receiver, and answers refused requests by status',
    Effect.fnUntraced(function* () {
        const webhook = yield* TailscaleEvent.webhook([Redacted.make(vectors.tailscale.secret)]);
        const events = yield* Effect.all(Record.map(samples, (rows) => Schema.decodeEffect(TailscaleEvent.Batch)(rows)));
        const batch = Object.values(events).flat();
        const deliveries = yield* Queue.unbounded<Effect.Success<ReturnType<typeof webhook.verify>>>();
        const text = encoder.encode('not JSON');
        const client = yield* webhook.receive((incoming) => Queue.offer(deliveries, incoming)).pipe(transport, Layer.build);
        yield* Effect.provide(webhook.deliver(url, { id: 'derived', event: batch }), client);
        const [signed, unparsed, badUtf8] = yield* Effect.all([webhook.sign('derived', vectors.tailscale.bytes), webhook.sign('derived', text), webhook.sign('derived', invalidUtf8Json)]);
        const unbounded = Headers.fromInput({ [Scheme.tailscale.signatureHeader]: 't=99999999999999999999,v1=00' });
        const statuses = yield* Effect.provide(
            Effect.all({
                accepted: post(signed, vectors.tailscale.bytes),
                forged: post(signed, text),
                unsigned: post(Headers.empty, text),
                unbounded: post(unbounded, text),
                unparsed: post(unparsed, text),
                badUtf8: post(badUtf8, invalidUtf8Json),
            }),
            client,
        );
        const received = yield* Queue.takeAll(deliveries);
        assert.deepStrictEqual(
            [Record.map(events, (rows) => Array.map(rows, ({ _tag }) => _tag)), statuses, Array.map(received, ({ id, event }) => [digest.test(id), event.length])],
            [
                Record.map(samples, (rows, tag) => Array.map(rows, Function.constant(tag))),
                { accepted: 204, forged: 401, unsigned: 401, unbounded: 401, unparsed: 400, badUtf8: 400 },
                [
                    [true, batch.length],
                    [true, 1],
                ],
            ],
        );
        assert.deepStrictEqual(received[0].event, batch);
        assert.strictEqual(Result.isSuccess(Schema.decodeResult(TailscaleEvent.EventType)('policyUpdate')), true);
        assert.strictEqual(Result.isFailure(Schema.decodeUnknownResult(TailscaleEvent.EventType)('unknownEvent')), true);
    }, Effect.provide(crypto)),
);
it.effect(
    'builds a signed JSON POST request that verifies cleanly',
    Effect.fnUntraced(function* () {
        const webhook = yield* makeWebhook(Scheme.standard, standard.secret);
        const built = yield* webhook.request(url, { id: standard.id, event: { test: 1 } });
        assert.strictEqual(built.method, 'POST');
        assert.strictEqual(Option.getOrUndefined(Headers.get(built.headers, 'content-type')), 'application/json');
        assert.strictEqual(built.body._tag, 'Uint8Array');
        const body = built.body._tag === 'Uint8Array' ? built.body.body : new Uint8Array();
        const verified = yield* webhook.verify(built.headers, body);
        assert.deepStrictEqual(verified, { id: standard.id, event: { test: 1 } });
    }, Effect.provide(crypto)),
);
it.effect(
    'processes a repeated delivery once, and retries a refused delivery under its id with a new timestamp until the attempt limit',
    Effect.fnUntraced(function* () {
        const webhook = yield* Webhook.make({ scheme: Scheme.standard, tolerance, payload: Counted, secrets: [Redacted.make(standard.secret)] });
        const [processed, stamps] = yield* Effect.all([Ref.make(Array.empty<string>()), Ref.make(Array.empty<Option.Option<readonly [string, string]>>())]);
        const accept = yield* webhook.queue({ name: 'inbox' }, ({ id, event }, attempts) => Ref.update(processed, Array.append(`${id}:${event.count}:${attempts}`)));
        const endpoint = Effect.gen(function* () {
            const { headers } = yield* HttpServerRequest.HttpServerRequest;
            const seen = yield* Ref.updateAndGet(stamps, Array.append(Option.all([Headers.get(headers, 'webhook-id'), Headers.get(headers, 'webhook-timestamp')])));
            return seen.length === 1 || Option.contains(Headers.get(headers, 'webhook-id'), 'msg_refused') ? HttpServerResponse.empty({ status: 503 }) : yield* webhook.receive(accept);
        });
        const client = yield* endpoint.pipe(transport, Layer.build);
        const offer = yield* webhook.queue({ name: 'outbox', maxAttempts: 3, retrySchedule: Schedule.spaced('1 minute') }, (queued) => webhook.deliver(url, queued)).pipe(Effect.provide(client));
        yield* Effect.all([offer({ id: 'msg_repeated', event: { count: 1 } }), offer({ id: 'msg_repeated', event: { count: 2 } })]);
        yield* TestClock.adjust('1 minute');
        yield* Effect.provide(webhook.deliver(url, { id: 'msg_repeated', event: { count: 1 } }), client);
        yield* offer({ id: 'msg_refused', event: { count: 3 } });
        yield* Effect.repeat(TestClock.adjust('1 minute'), { times: 4 });
        assert.deepStrictEqual(
            [yield* Ref.get(processed), yield* Ref.get(stamps)],
            [
                ['msg_repeated:1:1'],
                Array.map(
                    [
                        ['msg_repeated', '0'],
                        ['msg_repeated', '60'],
                        ['msg_repeated', '60'],
                        ['msg_refused', '60'],
                        ['msg_refused', '120'],
                        ['msg_refused', '180'],
                    ],
                    Option.some,
                ),
            ],
        );
    }, queues),
);
it.effect(
    'keeps processing deliveries after a handler dies',
    Effect.fnUntraced(function* () {
        const webhook = yield* Webhook.make({ scheme: Scheme.standard, tolerance, payload: Counted, secrets: [Redacted.make(standard.secret)] });
        const processed = yield* Ref.make(Array.empty<string>());
        const accept = yield* webhook.queue({ name: 'defects', maxAttempts: 2, retrySchedule: Schedule.spaced('1 minute') }, ({ id, event }, attempts) => (event.count === 0 ? Effect.die(id) : Ref.update(processed, Array.append(`${id}:${attempts}`))));
        yield* Effect.all([accept({ id: 'dies', event: { count: 0 } }), accept({ id: 'works', event: { count: 1 } })]);
        yield* Effect.repeat(TestClock.adjust('1 minute'), { times: 2 });
        assert.deepStrictEqual(yield* Ref.get(processed), ['works:1']);
    }, queues),
);
