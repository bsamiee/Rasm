import { layer as crypto } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Destination } from '@rasm/webhooks/destination';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { HttpSignature } from '@rasm/webhooks/signing/rfc9421';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Cause, Effect, Exit, Fiber, Function, Layer, Metric, Option, Queue, Record, Redacted, Ref, Result, Schedule, Schema, type Scope, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, ProblemDetails } from 'effect/http';
import { CircuitBreaker, PersistedQueue, Persistence, RateLimiter } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { encoder, invalidUtf8Json, makeEndpoint, makePair, outcome, standard, tolerance, vectors } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const url = 'https://hooks.test/sender';
const digest = /^[0-9a-f]{64}$/u;
const node = {
    nodeID: 'nFJw3SRKTM59',
    deviceName: 'alice-workstation1.yak-bebop.ts.net',
    managedBy: 'alice@example.com',
    actor: 'alice@example.com',
    url: 'https://console.tailscale.com/admin/machines/100.12.345.67',
};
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
const TypedEvent = Schema.Struct({ type: Schema.Literals(['order.created', 'order.cancelled']), id: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tenantSecrets: Readonly<Record<string, readonly [Redacted.Redacted<string>]>> = {
    t1: [Redacted.make(standard.secret)],
    t2: [Redacted.make(standard.foreign)],
};

const resolveTenant = (headers: Headers.Headers) => Effect.fromOption(Option.flatMap(Headers.get(headers, 'x-tenant'), (tenant) => Record.get(tenantSecrets, tenant)));

const queues = Effect.provide(Layer.mergeAll(crypto, Layer.provide(PersistedQueue.layer, PersistedQueue.layerStoreMemory), Persistence.layerBackingMemory));

const post = (headers: Headers.Headers, body: Uint8Array, contentType = 'application/json') =>
    HttpClientRequest.post(url, { headers }).pipe(
        HttpClientRequest.bodyUint8Array(body, contentType),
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

const tenantTransport = (handler: (request: Request) => Promise<Response>, tenant: string) =>
    Layer.provide(
        FetchHttpClient.layer,
        Layer.succeed(FetchHttpClient.Fetch, (input, init) => {
            const req = new Request(input, init);
            req.headers.set('x-tenant', tenant);
            return handler(req);
        }),
    );

const deliverStatus = <E, R>(effect: Effect.Effect<HttpClientResponse.HttpClientResponse, E, R>) =>
    Effect.match(effect, {
        onSuccess: Struct.get('status'),
        onFailure: (error) => (HttpClientError.isHttpClientError(error) && error.response !== undefined ? error.response.status : -1),
    });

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
        const [{ sender, receiver }, seen] = yield* Effect.all([makePair(Scheme.standard, standard.secret), Ref.make(Array.empty<string>())]);
        const app = Effect.gen(function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const delivery = yield* receiver.verify(incoming.headers, new Uint8Array(yield* incoming.arrayBuffer));
            assert.deepStrictEqual(delivery, { id: standard.id, event: { test: 1 } });
            yield* Ref.update(seen, Array.append(Option.getOrElse(Headers.get(incoming.headers, 'webhook-timestamp'), Function.constant(''))));
            return HttpServerResponse.empty({ status, headers: { location: url, 'retry-after': '120' } });
        });
        const retry: Schedule.Schedule<number, HttpClientError.HttpClientError> = Schedule.recurs(2).pipe(Schedule.while(HttpClient.retryAfterAtMost('5 minutes')));
        const sending = yield* sender.deliver(url, { id: standard.id, event: { test: 1 } }, { retry }).pipe(Effect.exit, Effect.provide(transport(app)), Effect.forkChild);
        yield* TestClock.adjust('239 seconds');
        const before = (yield* Ref.get(seen)).length;
        yield* TestClock.adjust('1 second');
        const recorded = yield* Ref.get(seen);
        assert.deepStrictEqual([Exit.isSuccess(yield* Fiber.join(sending)), before, recorded.length, recorded], [delivered, early, attempts, timestamps]);
    }, Effect.provide(crypto)),
);

it.effect(
    'decodes Tailscale variants, delivers a batch, returns RFC 9457 ProblemDetails on 401/415, and enforces MaxBodySize 413',
    Effect.fnUntraced(function* () {
        const secret = Redacted.make(vectors.tailscale.secret);
        const smallEndpoint = Endpoint.make({ protocol: Scheme.tailscale, payload: Tailscale.Batch, maxBodySize: '64 B' });
        const [sender, receiver, smallReceiver] = yield* Effect.all([Sender.make({ endpoint: Tailscale.endpoint, secrets: [secret], destination: Destination.permissive }), Receiver.make({ endpoint: Tailscale.endpoint, secrets: [secret] }), Receiver.make({ endpoint: smallEndpoint, secrets: [secret] })]);
        const events = yield* Effect.all(Record.map(samples, (rows) => Schema.decodeEffect(Tailscale.Batch)(rows)));
        const batch = Object.values(events).flat();
        const deliveries = yield* Queue.unbounded<Effect.Success<ReturnType<typeof receiver.verify>>>();
        const text = encoder.encode('not JSON');
        const client = yield* receiver.receive((incoming) => Queue.offer(deliveries, incoming)).pipe(transport, Layer.build);
        const smallClient = yield* smallReceiver.receive(() => Effect.void).pipe(transport, Layer.build);
        yield* Effect.provide(sender.deliver(url, { id: 'derived', event: batch }), client);
        const [signed, unparsed, badUtf8] = yield* Effect.all([sender.sign('derived', vectors.tailscale.bytes), sender.sign('derived', text), sender.sign('derived', invalidUtf8Json)]);
        const unbounded = Headers.fromInput({ [Scheme.tailscale.signatureHeader]: 't=99999999999999999999,v1=00' });
        const statuses = yield* Effect.provide(
            Effect.all({
                accepted: post(signed, vectors.tailscale.bytes),
                forged: post(signed, text),
                unsigned: post(Headers.empty, text),
                unbounded: post(unbounded, text),
                unparsed: post(unparsed, text),
                badUtf8: post(badUtf8, invalidUtf8Json),
                wrongMedia: post(signed, vectors.tailscale.bytes, 'text/plain'),
            }),
            client,
        );
        const tooLarge = yield* Effect.provide(post(signed, vectors.tailscale.bytes), smallClient);
        const problemResponse = yield* Effect.provide(HttpClientRequest.post(url, { headers: Headers.empty }).pipe(HttpClientRequest.bodyUint8Array(text, 'application/json'), HttpClient.execute), client);
        const problemBody = yield* problemResponse.json;
        const received = yield* Queue.takeAll(deliveries);
        assert.deepStrictEqual(
            [Record.map(events, Array.map(Struct.get('_tag'))), { ...statuses, tooLarge }, Array.map(received, ({ id, event }) => [digest.test(id), event.length])],
            [
                Record.map(samples, (rows, tag) => Array.map(rows, Function.constant(tag))),
                { accepted: 204, forged: 401, unsigned: 401, unbounded: 401, unparsed: 400, badUtf8: 400, wrongMedia: 415, tooLarge: 413 },
                [
                    [true, batch.length],
                    [true, 1],
                ],
            ],
        );
        assert.strictEqual(Option.getOrUndefined(Headers.get(problemResponse.headers, 'content-type'))?.startsWith(ProblemDetails.contentType), true);
        assert.deepStrictEqual(problemBody, { type: ProblemDetails.blankType, status: 401, title: 'Unauthorized' });
        assert.deepStrictEqual(received[0].event, batch);
        assert.strictEqual(Result.isSuccess(Schema.decodeResult(Tailscale.EventType)('policyUpdate')), true);
        assert.strictEqual(Result.isFailure(Schema.decodeUnknownResult(Tailscale.EventType)('unknownEvent')), true);
    }, Effect.provide(crypto)),
);

it.effect(
    'builds a signed JSON POST request and verifies over toWebHandler for both Standard Webhooks and RFC 9421',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* makePair(Scheme.standard, standard.secret);
        const built = yield* sender.request(url, { id: standard.id, event: { test: 1 } });
        assert.strictEqual(built.method, 'POST');
        assert.strictEqual(Option.getOrUndefined(Headers.get(built.headers, 'content-type')), 'application/json');
        const webHandler = yield* receiver.toWebHandler(({ id, event }) => Effect.succeed(HttpServerResponse.jsonUnsafe({ ok: true, id, event })));
        const bodyBytes = built.body._tag === 'Uint8Array' ? built.body.body : new Uint8Array();
        const response = yield* Effect.promise(() => webHandler(new Request(url, { method: 'POST', headers: { ...built.headers }, body: bodyBytes })));
        assert.strictEqual(response.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { ok: true, id: standard.id, event: { test: 1 } });
        const sigService = yield* Signature.Signature;
        const kp = yield* sigService.generateKeyPair(Signature.ed25519);
        const rfcEndpoint = makeEndpoint(HttpSignature.ed25519);
        const [rfcSender, rfcReceiver] = yield* Effect.all([Sender.make({ endpoint: rfcEndpoint, secrets: [{ keyid: 'k1', key: kp.privateKey }], destination: Destination.permissive }), Receiver.make({ endpoint: rfcEndpoint, secrets: [{ keyid: 'k1', key: kp.publicKey }] })]);
        const rfcReq = yield* rfcSender.request(url, { id: 'rfc_1', event: { signed: true } });
        const rfcBody = rfcReq.body._tag === 'Uint8Array' ? rfcReq.body.body : new Uint8Array();
        const rfcHandler = yield* rfcReceiver.toWebHandler(({ event }) => Effect.succeed(HttpServerResponse.jsonUnsafe(event)));
        const rfcRes = yield* Effect.promise(() => rfcHandler(new Request(url, { method: 'POST', headers: { ...rfcReq.headers }, body: rfcBody })));
        assert.strictEqual(rfcRes.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => rfcRes.json()), { signed: true });
    }, Effect.provide(crypto)),
);

it.live(
    'supports dynamic resolveSecrets, BackingPersistence TTL deduplication, Receiver.router, and OTel metrics',
    Effect.fnUntraced(function* () {
        const metricsLayer = Layer.succeed(Metric.MetricRegistry, new Map());
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Counted, tolerance });
        const [sender1, sender2, seen] = yield* Effect.all([Sender.make({ endpoint, secrets: [Redacted.make(standard.secret)], destination: Destination.permissive }), Sender.make({ endpoint, secrets: [Redacted.make(standard.foreign)], destination: Destination.permissive }), Ref.make(Array.empty<string>())]);
        const routerLayer = Receiver.router(
            [
                Receiver.mount(endpoint, {
                    path: '/events',
                    resolveSecrets: resolveTenant,
                    deduplicate: { storeId: 'test-dedup', ttl: '1 hour' },
                    handle: ({ id, event }) => (event.count < 0 ? Effect.fail('boom') : Ref.update(seen, Array.append(`${id}:${event.count}`))),
                }),
            ],
            { prefix: '/webhooks' },
        );
        const served = HttpRouter.toWebHandler(routerLayer.pipe(Layer.provideMerge(Layer.mergeAll(crypto, Persistence.layerBackingMemory, metricsLayer))));
        yield* Effect.addFinalizer(() => Effect.promise(served.dispose));
        const statuses = yield* Effect.forEach(
            [
                { sender: sender1, tenant: 't1', id: 'msg_1', count: 10 },
                { sender: sender1, tenant: 't1', id: 'msg_1', count: 10 },
                { sender: sender2, tenant: 't2', id: 'msg_2', count: -1 },
                { sender: sender2, tenant: 't2', id: 'msg_2', count: 20 },
            ],
            ({ sender, tenant, id, count }) => sender.deliver('https://hooks.test/webhooks/events', { id, event: { count } }).pipe(Effect.provide(tenantTransport(served.handler, tenant)), deliverStatus),
        ).pipe(Effect.provide(metricsLayer));
        const [consumed, sentOk, sentFailed] = yield* Effect.all([
            Metric.value(Metric.withAttributes(Receiver.metrics.consumedMessages, { 'messaging.system.name': 'webhook', 'messaging.operation.name': 'receive' })),
            Metric.value(Metric.withAttributes(Sender.metrics.sentMessages, { 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send' })),
            Metric.value(Metric.withAttributes(Sender.metrics.sentMessages, { 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send', 'error.type': 'HttpClientError' })),
        ]).pipe(Effect.provide(metricsLayer));
        assert.deepStrictEqual(statuses, [204, 204, 500, 204]);
        assert.deepStrictEqual(yield* Ref.get(seen), ['msg_1:10', 'msg_2:20']);
        assert.deepStrictEqual([consumed.count, sentOk.count, sentFailed.count], [4, 3, 1]);
    }, Effect.provide(crypto)),
);

it.effect(
    'processes queued inbox & outbox deliveries with concurrency, deduplication, dead-letter callbacks, and defect isolation',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Counted, tolerance });
        const [sender, receiver, processed, deadLetters] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(standard.secret)], destination: Destination.permissive }),
            Receiver.make({ endpoint, secrets: [Redacted.make(standard.secret)] }),
            Ref.make(Array.empty<string>()),
            Ref.make(Array.empty<string>()),
        ]);
        const accept = yield* receiver.queue({ name: 'inbox', concurrency: 2, maxAttempts: 2, retrySchedule: Schedule.spaced('1 minute'), onDeadLetter: ({ id }, _cause, attempts) => Ref.update(deadLetters, Array.append(`in:${id}:${attempts}`)) }, ({ id, event }, attempts) =>
            event.count === 0 ? Effect.die(id) : Ref.update(processed, Array.append(`${id}:${event.count}:${attempts}`)),
        );
        const app = Effect.gen(function* () {
            const { headers } = yield* HttpServerRequest.HttpServerRequest;
            return Option.contains(Headers.get(headers, 'webhook-id'), 'msg_refused') ? HttpServerResponse.empty({ status: 503 }) : yield* receiver.receive(accept);
        });
        const client = yield* app.pipe(transport, Layer.build);
        const enqueue = yield* sender.outbox({ name: 'outbox', concurrency: 2, maxAttempts: 2, retrySchedule: Schedule.spaced('1 minute'), onDeadLetter: ({ id }, _cause, attempts) => Ref.update(deadLetters, Array.append(`out:${id}:${attempts}`)) }).pipe(Effect.provide(client));
        yield* Effect.all([enqueue({ url, id: 'msg_ok', event: { count: 1 } }), enqueue({ url, id: 'msg_ok', event: { count: 2 } }), enqueue({ url, id: 'msg_die', event: { count: 0 } }), enqueue({ url, id: 'msg_refused', event: { count: 3 } })]);
        yield* Effect.repeat(TestClock.adjust('1 minute'), { times: 4 });
        assert.deepStrictEqual(yield* Ref.get(processed), ['msg_ok:1:1']);
        assert.deepStrictEqual((yield* Ref.get(deadLetters)).toSorted(), ['in:msg_die:2', 'out:msg_refused:2']);
    }, queues),
);

it.effect(
    'enforces Sender Destination guard, CircuitBreaker, RateLimiter, followRedirects manual 302 rejection, and timeout',
    Effect.fnUntraced(
        function* () {
            const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: TypedEvent, tolerance, eventType: Struct.get('type') });
            const breaker = yield* CircuitBreaker.make({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '30 seconds' });
            const limiter = yield* RateLimiter.RateLimiter;
            const calls = yield* Ref.make(0);
            const publicSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(standard.secret)] });
            const blocked = yield* Effect.flip(
                publicSender.deliver('http://127.0.0.1/hook', { event: { type: 'order.created', id: 'o1' } }).pipe(
                    Effect.provide(
                        transport(
                            Effect.as(
                                Ref.update(calls, (n) => n + 1),
                                HttpServerResponse.empty(),
                            ),
                        ),
                    ),
                ),
            );
            assert.strictEqual(blocked._tag === 'WebhookError' && blocked.reason._tag === 'BlockedDestination', true);
            assert.strictEqual(yield* Ref.get(calls), 0);

            const guardedSender = yield* Sender.make({
                endpoint,
                secrets: [Redacted.make(standard.secret)],
                destination: Destination.permissive,
                timeout: '2 seconds',
                circuitBreaker: breaker,
                rateLimiter: { limiter, limit: 10, window: '1 second', times: 0 },
            });
            const failClient = yield* transport(
                Effect.as(
                    Ref.update(calls, (n) => n + 1),
                    HttpServerResponse.empty({ status: 503 }),
                ),
            ).pipe(Layer.build);
            const firstFail = yield* Effect.flip(guardedSender.deliver(url, { event: { type: 'order.created', id: 'o2' } }).pipe(Effect.provide(failClient)));
            const circuitOpen = yield* Effect.flip(guardedSender.deliver(url, { event: { type: 'order.created', id: 'o3' } }).pipe(Effect.provide(failClient)));
            assert.strictEqual(firstFail._tag, 'HttpClientError');
            assert.strictEqual(circuitOpen._tag, 'CircuitBreakerError');
            assert.strictEqual(yield* Ref.get(calls), 1);

            const seenRedirects: globalThis.RequestInit['redirect'][] = [];
            const redirectClient = Layer.provide(
                FetchHttpClient.layer,
                Layer.succeed(FetchHttpClient.Fetch, (_input, init) => {
                    seenRedirects.push(init?.redirect);
                    return Promise.resolve(new Response(null, { status: 302, headers: { location: 'https://hooks.test/redirected' } }));
                }),
            );
            const manualSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(standard.secret)], destination: Destination.permissive, followRedirects: false });
            const redirectFail = yield* Effect.flip(manualSender.deliver(url, { event: { type: 'order.created', id: 'o-redir' } }).pipe(Effect.provide(redirectClient)));
            assert.deepStrictEqual(HttpClientError.isHttpClientError(redirectFail) ? [redirectFail.reason._tag, redirectFail.response?.status] : [redirectFail._tag], ['StatusCodeError', 302]);
            assert.deepStrictEqual(seenRedirects, ['manual']);

            const slowSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(standard.secret)], destination: Destination.permissive, timeout: '50 millis' });
            const slowFiber = yield* Effect.flip(slowSender.deliver(url, { event: { type: 'order.created', id: 'o-slow' } }).pipe(Effect.provide(transport(Effect.as(Effect.sleep('5 seconds'), HttpServerResponse.empty()))))).pipe(Effect.forkChild);
            yield* TestClock.adjust('50 millis');
            const timedOut = yield* Fiber.join(slowFiber);
            assert.deepStrictEqual(HttpClientError.isHttpClientError(timedOut) ? [timedOut.reason._tag, Cause.isTimeoutError(timedOut.reason.cause)] : [timedOut._tag], ['TransportError', true]);
        },
        Effect.provide([crypto, CircuitBreaker.layerStoreMemory(), Layer.provide(RateLimiter.layer, RateLimiter.layerStoreMemory)]),
    ),
);

it.effect(
    'broadcasts events with eventTypes filtering, failure isolation, and per-subscriber secrets',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: TypedEvent, tolerance, eventType: Struct.get('type') });
        const [fanoutSender, defaultReceiver, customReceiver, seen] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(standard.secret)], destination: Destination.permissive }),
            Receiver.make({ endpoint, secrets: [Redacted.make(standard.secret)] }),
            Receiver.make({ endpoint, secrets: [Redacted.make(standard.foreign)] }),
            Ref.make(Array.empty<string>()),
        ]);
        const fanoutApp = Effect.gen(function* () {
            const req = yield* HttpServerRequest.HttpServerRequest;
            if (req.url.includes('/fail')) {
                return HttpServerResponse.empty({ status: 500 });
            }
            const body = new Uint8Array(yield* req.arrayBuffer);
            const isCustom = req.url.includes('/custom');
            const [primary, secondary] = yield* Effect.all([outcome((isCustom ? customReceiver : defaultReceiver).verify(req.headers, body)), outcome((isCustom ? defaultReceiver : customReceiver).verify(req.headers, body))]);
            assert.deepStrictEqual([primary, secondary], ['verified', 'Mismatch']);
            yield* Ref.update(seen, Array.append(req.url));
            return HttpServerResponse.empty();
        });
        const outcomes = yield* fanoutSender
            .broadcast(
                [
                    { id: 'sub-created', url: 'https://hooks.test/ok', eventTypes: ['order.created'] },
                    { id: 'sub-custom', url: 'https://hooks.test/custom', eventTypes: ['order.created'], secrets: [Redacted.make(standard.foreign)] },
                    { id: 'sub-cancelled', url: 'https://hooks.test/skip', eventTypes: ['order.cancelled'] },
                    { id: 'sub-broken', url: 'https://hooks.test/fail' },
                ],
                { type: 'order.created', id: 'o4' },
                { concurrency: 2 },
            )
            .pipe(Effect.provide(transport(fanoutApp)));
        assert.deepStrictEqual(
            outcomes.map(({ subscriberId, outcome: result }) => [subscriberId, Result.isSuccess(result)]),
            [
                ['sub-created', true],
                ['sub-custom', true],
                ['sub-broken', false],
            ],
        );
        assert.deepStrictEqual((yield* Ref.get(seen)).toSorted(), ['/custom', '/ok']);
    }, Effect.provide(crypto)),
);
