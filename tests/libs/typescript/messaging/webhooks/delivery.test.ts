import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Destination } from '@rasm/webhooks/destination';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Discord } from '@rasm/webhooks/providers/discord';
import { Doppler } from '@rasm/webhooks/providers/doppler';
import { Linear } from '@rasm/webhooks/providers/linear';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Slack } from '@rasm/webhooks/providers/slack';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Vercel } from '@rasm/webhooks/providers/vercel';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { HttpSignature } from '@rasm/webhooks/signing/http-signature';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { CloudEvent, HTTP } from 'cloudevents';
import { Array, Cause, DateTime, Effect, Exit, Fiber, Function, Layer, Metric, Number, Option, Queue, Record, Redacted, Ref, Result, Schedule, Schema, type Scope, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpEffect, HttpRouter, HttpServerRequest, HttpServerResponse, ProblemDetails } from 'effect/http';
import { CircuitBreaker, PersistedQueue, Persistence, RateLimiter } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { encoder, invalidUtf8Json, makeEndpoint, makePair, outcome, tolerance, vectors } = Fixture;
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
        { ...envelope, type: 'futureEvent', data: null },
        { ...envelope, type: 'nodeCreated', data: { nodeID: node.nodeID } },
    ],
    Webhook: [
        { ...envelope, type: 'test', data: null },
        { ...envelope, type: 'webhookUpdated' },
    ],
    Misconfiguration: [{ ...envelope, type: 'subnetIPForwardingNotEnabled', data: null }],
    TailnetLock: [{ ...envelope, type: 'nodeNeedsSignature', data: null }],
    User: [{ ...envelope, type: 'userCreated', data: null }],
    Node: [
        { ...envelope, type: 'nodeCreated', data: node },
        { ...envelope, type: 'nodeAuthorized', data: node },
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
    t1: [Redacted.make(vectors.standard.secret)],
    t2: [Redacted.make(vectors.standard.foreign)],
};

const queues = Effect.provide(Layer.mergeAll(layer, Layer.provide(PersistedQueue.layer, PersistedQueue.layerStoreMemory), Persistence.layerBackingMemory));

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
        const [{ sender, receiver }, seen] = yield* Effect.all([makePair(Scheme.standard, vectors.standard.secret), Ref.make(Array.empty<string>())]);
        const app = Effect.gen(function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const delivery = yield* receiver.verify(incoming.headers, new Uint8Array(yield* incoming.arrayBuffer));
            assert.deepStrictEqual(delivery, { id: vectors.standard.id, event: { test: 1 }, queryAuth: false });
            yield* Ref.update(seen, Array.append(Option.getOrElse(Headers.get(incoming.headers, 'webhook-timestamp'), Function.constant(''))));
            return HttpServerResponse.empty({ status, headers: { location: url, 'retry-after': '120' } });
        });
        const retry: Schedule.Schedule<number, HttpClientError.HttpClientError> = Schedule.recurs(2).pipe(Schedule.while(HttpClient.retryAfterAtMost('5 minutes')));
        const sending = yield* sender.deliver(url, { id: vectors.standard.id, event: { test: 1 } }, { retry }).pipe(Effect.exit, Effect.provide(transport(app)), Effect.forkChild);
        yield* TestClock.adjust('239 seconds');
        const before = (yield* Ref.get(seen)).length;
        yield* TestClock.adjust('1 second');
        const recorded = yield* Ref.get(seen);
        assert.deepStrictEqual([Exit.isSuccess(yield* Fiber.join(sending)), before, recorded.length, recorded], [delivered, early, attempts, timestamps]);
    }, Effect.provide(layer)),
);

it.effect(
    'decodes Tailscale variants, delivers a batch, returns RFC 9457 ProblemDetails on 401/415, and enforces MaxBodySize 413',
    Effect.fnUntraced(function* () {
        const secret = Redacted.make(vectors.tailscale.secret);
        const smallEndpoint = Tailscale.with({ maxBodySize: '64 B' });
        const [sender, receiver, smallReceiver] = yield* Effect.all([Sender.make({ endpoint: Tailscale, secrets: [secret], destination: Destination.permissive }), Receiver.make({ endpoint: Tailscale, secrets: [secret] }), Receiver.make({ endpoint: smallEndpoint, secrets: [secret] })]);
        const events = yield* Effect.all(Record.map(samples, (rows) => Schema.decodeEffect(Tailscale.payload)(rows)));
        const batch = Record.values(events).flat();
        const deliveries = yield* Queue.unbounded<Parameters<Parameters<typeof receiver.receive>[0]>[0]>();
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
        assert.strictEqual(Result.isSuccess(Schema.decodeResult(Tailscale.payload.value.cases.Policy.fields.type)('policyUpdate')), true);
        assert.strictEqual(Result.isFailure(Schema.decodeUnknownResult(Tailscale.payload.value.cases.Policy.fields.type)('unknownEvent')), true);
        assert.deepStrictEqual(Tailscale.eventTypeOf(events.Policy), Option.some('policyUpdate'));
        assert.deepStrictEqual(Tailscale.eventTypeOf(batch), Option.none());
    }, Effect.provide(layer)),
);

it.effect(
    'builds a signed JSON POST request and verifies over toWebHandler for both Standard Webhooks and RFC 9421',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* makePair(Scheme.standard, vectors.standard.secret);
        const built = yield* sender.request(url, { id: vectors.standard.id, event: { test: 1 } });
        assert.strictEqual(built.method, 'POST');
        assert.strictEqual(Option.getOrUndefined(Headers.get(built.headers, 'content-type')), 'application/json');
        const webHandler = yield* receiver.toWebHandler(({ id, event }) => Effect.succeed(HttpServerResponse.jsonUnsafe({ ok: true, id, event })));
        const bodyBytes = built.body._tag === 'Uint8Array' ? built.body.body : new Uint8Array();
        const response = yield* Effect.promise(() => webHandler(new Request(url, { method: 'POST', headers: { ...built.headers }, body: bodyBytes })));
        assert.strictEqual(response.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { ok: true, id: vectors.standard.id, event: { test: 1 } });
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
    }, Effect.provide(layer)),
);

it.live(
    'supports dynamic resolveSecrets, BackingPersistence TTL deduplication, Receiver.router, and OTel metrics',
    Effect.fnUntraced(function* () {
        const metricsLayer = Layer.succeed(Metric.MetricRegistry, new Map());
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Counted, tolerance });
        const [sender1, sender2, seen] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], destination: Destination.permissive }),
            Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.foreign)], destination: Destination.permissive }),
            Ref.make(Array.empty<string>()),
        ]);
        const routerLayer = Receiver.router(
            [
                Receiver.mount(endpoint, {
                    path: '/events',
                    resolveSecrets: (headers) =>
                        Headers.get(headers, 'x-tenant').pipe(
                            Option.flatMap((tenant) => Record.get(tenantSecrets, tenant)),
                            Effect.fromOption,
                        ),
                    deduplicate: { storeId: 'test-dedup', ttl: '1 hour' },
                    handle: ({ id, event }) => (event.count < 0 ? Effect.fail('boom') : Ref.update(seen, Array.append(`${id}:${event.count}`))),
                }),
            ],
            { prefix: '/webhooks' },
        );
        const served = HttpRouter.toWebHandler(routerLayer.pipe(Layer.provideMerge(Layer.mergeAll(layer, Persistence.layerBackingMemory, metricsLayer))));
        yield* Effect.addFinalizer(() => Effect.promise(served.dispose));
        const statuses = yield* Effect.forEach(
            [
                { sender: sender1, tenant: 't1', id: 'msg_1', count: 10 },
                { sender: sender1, tenant: 't1', id: 'msg_1', count: 10 },
                { sender: sender2, tenant: 't2', id: 'msg_2', count: -1 },
                { sender: sender2, tenant: 't2', id: 'msg_2', count: 20 },
            ],
            ({ sender, tenant, id, count }) =>
                sender.deliver('https://hooks.test/webhooks/events', { id, event: { count } }).pipe(
                    Effect.provide(
                        Layer.provide(
                            FetchHttpClient.layer,
                            Layer.succeed(FetchHttpClient.Fetch, (input, init) => {
                                const req = new Request(input, init);
                                req.headers.set('x-tenant', tenant);
                                return served.handler(req);
                            }),
                        ),
                    ),
                    deliverStatus,
                ),
        ).pipe(Effect.provide(metricsLayer));
        const [consumed, sentOk, sentFailed] = yield* Effect.all([
            Receiver.delivery.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'receive' }), Metric.value),
            Sender.delivery.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send' }), Metric.value),
            Sender.delivery.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send', 'error.type': 'HttpClientError' }), Metric.value),
        ]).pipe(Effect.provide(metricsLayer));
        const negativeTtl = yield* Effect.flip(Receiver.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], deduplicate: { storeId: 'neg-dedup', ttl: '-1 seconds' } })).pipe(Effect.provide(Persistence.layerBackingMemory));
        assert.strictEqual(negativeTtl._tag, 'IllegalArgumentError');
        assert.deepStrictEqual(statuses, [204, 204, 500, 204]);
        assert.deepStrictEqual(yield* Ref.get(seen), ['msg_1:10', 'msg_2:20']);
        assert.deepStrictEqual([consumed.count, sentOk.count, sentFailed.count], [4, 3, 1]);
    }, Effect.provide(layer)),
);

it.effect(
    'processes queued inbox & outbox deliveries with concurrency, deduplication, dead-letter callbacks, and defect isolation',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Counted, tolerance });
        const [sender, receiver, processed, deadLetters] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], destination: Destination.permissive }),
            Receiver.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)] }),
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
            const publicSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)] });
            const blocked = yield* Effect.flip(publicSender.deliver('http://127.0.0.1/hook', { event: { type: 'order.created', id: 'o1' } }).pipe(Effect.provide(calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty()), transport))));
            assert.strictEqual(blocked._tag === 'WebhookError' && blocked.reason._tag === 'BlockedDestination', true);
            assert.strictEqual(yield* Ref.get(calls), 0);

            const guardedSender = yield* Sender.make({
                endpoint,
                secrets: [Redacted.make(vectors.standard.secret)],
                destination: Destination.permissive,
                timeout: '2 seconds',
                circuitBreaker: breaker,
                rateLimiter: { limiter, limit: 10, window: '1 second', times: 0 },
            });
            const failClient = yield* calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ status: 503 })), transport, Layer.build);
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
            const manualSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], destination: Destination.permissive, followRedirects: false });
            const redirectFail = yield* Effect.flip(manualSender.deliver(url, { event: { type: 'order.created', id: 'o-redir' } }).pipe(Effect.provide(redirectClient)));
            assert.deepStrictEqual(HttpClientError.isHttpClientError(redirectFail) ? [redirectFail.reason._tag, redirectFail.response?.status] : [redirectFail._tag], ['StatusCodeError', 302]);
            assert.deepStrictEqual(seenRedirects, ['manual']);

            const slowSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], destination: Destination.permissive, timeout: '50 millis' });
            const slowFiber = yield* Effect.flip(slowSender.deliver(url, { event: { type: 'order.created', id: 'o-slow' } }).pipe(Effect.provide(Effect.sleep('5 seconds').pipe(Effect.as(HttpServerResponse.empty()), transport)))).pipe(Effect.forkChild);
            yield* TestClock.adjust('50 millis');
            const timedOut = yield* Fiber.join(slowFiber);
            assert.deepStrictEqual(HttpClientError.isHttpClientError(timedOut) ? [timedOut.reason._tag, Cause.isTimeoutError(timedOut.reason.cause)] : [timedOut._tag], ['TransportError', true]);
        },
        Effect.provide([layer, CircuitBreaker.layerStoreMemory(), Layer.provide(RateLimiter.layer, RateLimiter.layerStoreMemory)]),
    ),
);

it.effect(
    'broadcasts events with eventTypes filtering, failure isolation, and per-subscriber secrets',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: TypedEvent, tolerance, eventType: Struct.get('type') });
        const [fanoutSender, defaultReceiver, customReceiver, seen] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], destination: Destination.permissive }),
            Receiver.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)] }),
            Receiver.make({ endpoint, secrets: [Redacted.make(vectors.standard.foreign)] }),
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
                    { id: 'sub-custom', url: 'https://hooks.test/custom', eventTypes: ['order.created'], secrets: [Redacted.make(vectors.standard.foreign)] },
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
    }, Effect.provide(layer)),
);

it.effect(
    'enforces CloudEvents HTTP 1.1 Web Hooks Abuse Protection, Bearer query Cache-Control, and interoperates with cloudevents@10.0.0',
    Effect.fnUntraced(function* () {
        const token = Redacted.make('ce-bearer-token');
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], destination: Destination.permissive, origin: 'events.sender.example' });
        const receiver = yield* Receiver.make({
            endpoint: CloudEvents,
            secrets: [token],
            abuseProtection: {
                allowedOrigins: ['events.sender.example'],
                allowedRate: 120,
                requireOriginHeader: true,
            },
        });
        const seen = yield* Ref.make(Array.empty<string>());
        const app = receiver.receive(({ id, event }) => Ref.update(seen, Array.append(`${id}:${event.type}`)));
        const client = yield* app.pipe(transport, Layer.build);

        const preflightGranted = yield* Effect.provide(sender.preflight(url, { rate: 60 }), client);
        const preflightClamped = yield* Effect.provide(sender.preflight(url, { rate: 200 }), client);
        assert.deepStrictEqual(preflightGranted, { allowedOrigin: 'events.sender.example', allowedRate: Option.some(60) });
        assert.deepStrictEqual(preflightClamped, { allowedOrigin: 'events.sender.example', allowedRate: Option.some(120) });

        const deniedPreflight = yield* Effect.provide(HttpClientRequest.options(url, { headers: { 'webhook-request-origin': 'evil.example' } }).pipe(HttpClient.execute, Effect.map(Struct.get('status'))), client);
        const disallowedMethod = yield* Effect.provide(
            HttpClientRequest.get(url).pipe(
                HttpClient.execute,
                Effect.map((res) => [res.status, Option.getOrUndefined(Headers.get(res.headers, 'allow'))]),
            ),
            client,
        );
        assert.strictEqual(deniedPreflight, 403);
        assert.deepStrictEqual(disallowedMethod, [405, 'POST, OPTIONS']);

        const ce = new CloudEvent({ id: 'ce-1', source: 'https://events.sender.example/orders', type: 'com.example.order.created', time: '2026-01-01T00:00:00.000Z', data: { total: 42 } });
        const structured = HTTP.structured(ce);
        const rawBytes = encoder.encode(typeof structured.body === 'string' ? structured.body : '');
        const queryResponse = yield* Effect.provide(HttpClientRequest.post(`${url}?access_token=ce-bearer-token`, { headers: { 'webhook-request-origin': 'events.sender.example' } }).pipe(HttpClientRequest.bodyUint8Array(rawBytes, 'application/cloudevents+json'), HttpClient.execute), client);
        assert.strictEqual(queryResponse.status, 204);
        assert.strictEqual(Option.getOrUndefined(Headers.get(queryResponse.headers, 'cache-control')), 'private');

        const missingOrigin = yield* Effect.provide(HttpClientRequest.post(url, { headers: { authorization: 'Bearer ce-bearer-token' } }).pipe(HttpClientRequest.bodyUint8Array(rawBytes, 'application/cloudevents+json'), HttpClient.execute, Effect.map(Struct.get('status'))), client);
        assert.strictEqual(missingOrigin, 403);

        const optionalOriginReceiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: ['events.sender.example'], requireOriginHeader: false } });
        const optionalOriginClient = yield* optionalOriginReceiver.receive(() => Effect.void).pipe(transport, Layer.build);
        const [noOriginAllowed, evilOriginRejected] = yield* Effect.provide(
            Effect.all([
                HttpClientRequest.post(url, { headers: { authorization: 'Bearer ce-bearer-token' } }).pipe(HttpClientRequest.bodyUint8Array(rawBytes, 'application/cloudevents+json'), HttpClient.execute, Effect.map(Struct.get('status'))),
                HttpClientRequest.post(url, { headers: { authorization: 'Bearer ce-bearer-token', 'webhook-request-origin': 'evil.example' } }).pipe(HttpClientRequest.bodyUint8Array(rawBytes, 'application/cloudevents+json'), HttpClient.execute, Effect.map(Struct.get('status'))),
            ]),
            optionalOriginClient,
        );
        assert.deepStrictEqual([noOriginAllowed, evilOriginRejected], [204, 403]);

        const nullOptional = yield* CloudEvents.decode(encoder.encode('{"specversion":"1.0","id":"ce-null","source":"https://events.sender.example","type":"com.example.null","datacontenttype":null,"dataschema":null,"subject":null,"time":null}'));
        assert.strictEqual('subject' in nullOptional || 'time' in nullOptional, false);
        const bothDataError = yield* Effect.flip(CloudEvents.decode(encoder.encode('{"specversion":"1.0","id":"ce-both","source":"https://events.sender.example","type":"com.example.both","data":{"ok":true},"data_base64":"AQID"}')));
        assert.strictEqual(bothDataError._tag, 'SchemaError');
        const binaryCe = new CloudEvent({ id: 'ce-bin', source: 'https://events.sender.example', type: 'com.example.binary', datacontenttype: 'application/octet-stream', data_base64: 'AQIDBA==' });
        const binaryWire = HTTP.structured(binaryCe);
        const decodedBinary = yield* CloudEvents.decode(encoder.encode(typeof binaryWire.body === 'string' ? binaryWire.body : ''));
        assert.deepStrictEqual(decodedBinary.data_base64, Uint8Array.from([1, 2, 3, 4]));
        const encodedBinary = new TextDecoder().decode(yield* CloudEvents.encode(decodedBinary));
        const parsedBinary = HTTP.toEvent({ headers: { 'content-type': 'application/cloudevents+json' }, body: encodedBinary });
        assert.strictEqual(!Array.isArray(parsedBinary) && parsedBinary.data_base64 === 'AQIDBA==', true);

        const outbound = yield* sender.request(url, {
            event: {
                specversion: '1.0',
                id: 'ce-2',
                source: 'https://events.sender.example/orders',
                type: 'com.example.order.shipped',
                time: DateTime.makeUnsafe('2026-01-01T00:00:00.000Z'),
                data: { tracking: 'TRK-1' },
            },
        });
        const outboundBody = outbound.body._tag === 'Uint8Array' ? new TextDecoder().decode(outbound.body.body) : '';
        const parsedByOracle = HTTP.toEvent({ headers: { ...outbound.headers }, body: outboundBody });
        assert.strictEqual(!Array.isArray(parsedByOracle) && parsedByOracle.id === 'ce-2' && parsedByOracle.type === 'com.example.order.shipped', true);
        yield* Effect.provide(sender.deliver(url, { event: yield* CloudEvents.decode(rawBytes) }), client);
        assert.deepStrictEqual(yield* Ref.get(seen), ['ce-1:com.example.order.created', 'ce-1:com.example.order.created']);
    }, Effect.provide(layer)),
);

it.effect(
    'completes Standard Webhooks WEV-v1 HTTP challenge verification between Sender.verifyEndpoint and Receiver.receive',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* makePair(Scheme.standard, vectors.standard.secret);
        const app = receiver.receive(() => Effect.void);
        const client = yield* app.pipe(transport, Layer.build);
        yield* Effect.provide(sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }), client);
        const badClient = yield* HttpServerResponse.empty({ status: 204, headers: { 'webhook-challenge-response': 'v1,invalid' } }).pipe(Effect.succeed, transport, Layer.build);
        const mismatch = yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(badClient), Effect.flip);
        assert.strictEqual(mismatch._tag === 'WebhookError' && mismatch.reason._tag === 'Mismatch', true);

        const calls = yield* Ref.make(0);
        const countingClient = yield* calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty()), transport, Layer.build);
        const githubSender = yield* Sender.make({ endpoint: makeEndpoint(Scheme.github), secrets: [Redacted.make('gh-secret')], destination: Destination.permissive });
        const [unsupportedScheme, emptyChallenge] = yield* Effect.provide(Effect.all([Effect.flip(githubSender.verifyEndpoint(url)), Effect.flip(sender.verifyEndpoint(url, { challenge: '' }))]), countingClient);
        assert.deepStrictEqual([unsupportedScheme._tag, emptyChallenge._tag, yield* Ref.get(calls)], ['IllegalArgumentError', 'IllegalArgumentError', 0]);
    }, Effect.provide(layer)),
);

it.effect(
    'blocks SSRF redirect targets when followRedirects is enabled and re-signs safe redirects',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: TypedEvent, tolerance });
        const publicSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], followRedirects: true });
        const ssrfRedirect = Layer.provide(
            FetchHttpClient.layer,
            Layer.succeed(FetchHttpClient.Fetch, (input) => {
                const target = new Request(input).url;
                return Promise.resolve(target.includes('start.example') ? new Response(null, { status: 307, headers: { location: 'http://127.0.0.1/internal' } }) : new Response(null, { status: 204 }));
            }),
        );
        const blocked = yield* Effect.flip(publicSender.deliver('https://start.example/hook', { event: { type: 'order.created', id: 'r1' } }).pipe(Effect.provide(ssrfRedirect)));
        assert.strictEqual(blocked._tag === 'WebhookError' && blocked.reason._tag === 'BlockedDestination', true);

        const receiver = yield* Receiver.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)] });
        const seenTargets = yield* Ref.make(Array.empty<string>());
        const safeSender = yield* Sender.make({ endpoint, secrets: [Redacted.make(vectors.standard.secret)], destination: Destination.permissive, followRedirects: true });
        const safeRedirect = transport(
            Effect.gen(function* () {
                const req = yield* HttpServerRequest.HttpServerRequest;
                if (req.url.endsWith('/hop1')) {
                    return HttpServerResponse.empty({ status: 307, headers: { location: 'https://hooks.test/hop2' } });
                }
                const body = new Uint8Array(yield* req.arrayBuffer);
                yield* Ref.update(seenTargets, Array.append(req.url));
                yield* receiver.verify(req.headers, body, { method: req.method, url: `https://hooks.test${req.url}` });
                return HttpServerResponse.empty({ status: 204 });
            }),
        );
        const response = yield* safeSender.deliver('https://hooks.test/hop1', { event: { type: 'order.created', id: 'r2' } }).pipe(Effect.provide(safeRedirect));
        assert.strictEqual(response.status, 204);
        assert.deepStrictEqual(yield* Ref.get(seenTargets), ['/hop2']);
    }, Effect.provide(layer)),
);

it.effect(
    'handles Slack url_verification, Discord Ping, Linear/Vercel payload timestamp replay, and Stripe/Paddle/Doppler endpoints',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_000_000);
        const secret = Redacted.make('provider-secret');

        const [slackSender, slackReceiver] = yield* Effect.all([Sender.make({ endpoint: Slack, secrets: [secret], destination: Destination.permissive }), Receiver.make({ endpoint: Slack, secrets: [secret] })]);
        const slackHandler = yield* slackReceiver.toWebHandler(() => Effect.die('handshake must bypass handler'));
        const slackReq = yield* slackSender.request(url, { event: { type: 'url_verification', token: 'tok', challenge: 'slack-challenge-99' } });
        const slackBody = slackReq.body._tag === 'Uint8Array' ? slackReq.body.body : new Uint8Array();
        const slackRes = yield* Effect.promise(() => slackHandler(new Request(url, { method: 'POST', headers: { ...slackReq.headers }, body: slackBody })));
        assert.strictEqual(slackRes.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => slackRes.json()), { challenge: 'slack-challenge-99' });
        const slackCallbackBytes = yield* Slack.encode({
            type: 'event_callback',
            token: 'tok',
            api_app_id: 'A1',
            event_id: 'Ev1',
            event_time: DateTime.makeUnsafe(1_700_000_000_000),
            event: { type: 'app_mention', user: 'U1' },
            team_id: null,
            enterprise_id: 'E123',
        });
        const slackRateLimitedBytes = yield* Slack.encode({ type: 'app_rate_limited', token: 'tok', team_id: 'T1', api_app_id: 'A1', minute_rate_limited: DateTime.makeUnsafe(1_700_000_000_000) });
        const [slackCallback, slackRateLimited] = yield* Effect.all([slackReceiver.verify(yield* slackSender.sign('ignored', slackCallbackBytes), slackCallbackBytes), slackReceiver.verify(yield* slackSender.sign('ignored', slackRateLimitedBytes), slackRateLimitedBytes)]);
        assert.deepStrictEqual([slackCallback.id, Slack.eventTypeOf(slackCallback.event), Slack.handshakeOf(slackCallback.event), Slack.eventTypeOf(slackRateLimited.event)], ['Ev1', Option.some('app_mention'), Option.none(), Option.some('app_rate_limited')]);

        const sigService = yield* Signature.Signature;
        const discordPair = yield* sigService.generateKeyPair(Signature.ed25519);
        const [discordSender, discordReceiver] = yield* Effect.all([Sender.make({ endpoint: Discord, secrets: [discordPair.privateKey], destination: Destination.permissive }), Receiver.make({ endpoint: Discord, secrets: [discordPair.publicKey] })]);
        const discordHandler = yield* discordReceiver.toWebHandler(() => Effect.die('ping must bypass handler'));
        const discordReq = yield* discordSender.request(url, { event: { _tag: 'Ping', version: 1, application_id: 'app-1', type: 0 } });
        const discordBody = discordReq.body._tag === 'Uint8Array' ? discordReq.body.body : new Uint8Array();
        const discordRes = yield* Effect.promise(() => discordHandler(new Request(url, { method: 'POST', headers: { ...discordReq.headers }, body: discordBody })));
        assert.strictEqual(discordRes.status, 204);
        const discordEvents = yield* Effect.forEach(
            [
                '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_AUTHORIZED","timestamp":"2026-01-01T00:00:00.000Z","data":{"user":"u1"}}}',
                '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_AUTHORIZED","timestamp":"2026-01-01T00:00:00.000Z","data":null}}',
                '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_DEAUTHORIZED","timestamp":"2026-01-01T00:00:00.000Z"}}',
            ],
            (raw) => Discord.decode(encoder.encode(raw)),
        );
        assert.deepStrictEqual(
            discordEvents.map((event) => [event._tag, Discord.eventTypeOf(event), Discord.handshakeOf(event)]),
            [
                ['Event', Option.some('APPLICATION_AUTHORIZED'), Option.none()],
                ['Event', Option.some('APPLICATION_AUTHORIZED'), Option.none()],
                ['Event', Option.some('APPLICATION_DEAUTHORIZED'), Option.none()],
            ],
        );

        const [linearSender, linearReceiver] = yield* Effect.all([Sender.make({ endpoint: Linear, secrets: [secret], destination: Destination.permissive }), Receiver.make({ endpoint: Linear, secrets: [secret] })]);
        const staleLinearBytes = yield* Linear.encode({
            action: 'create',
            type: 'Issue',
            createdAt: DateTime.makeUnsafe(1_700_000_000_000),
            data: { id: 'iss_1' },
            actor: null,
            updatedFrom: null,
            url: null,
            organizationId: 'org_1',
            webhookTimestamp: DateTime.makeUnsafe(1_700_000_000_000 - 120_000),
            webhookId: 'wh_1',
        });
        const staleLinearHeaders = yield* linearSender.sign('lin_1', staleLinearBytes);
        assert.strictEqual(yield* outcome(linearReceiver.verify(staleLinearHeaders, staleLinearBytes)), 'Stale');
        const linearSla = yield* Linear.decode(encoder.encode('{"action":"breach","type":"IssueSLA","organizationId":"org_1","webhookId":"wh_2","createdAt":"2023-11-14T22:13:20.000Z","webhookTimestamp":1700000000000,"issueData":{"id":"iss_2"},"url":null}'));
        assert.deepStrictEqual(Linear.eventTypeOf(linearSla), Option.some('IssueSLA.breach'));

        const [vercelSender, vercelReceiver] = yield* Effect.all([Sender.make({ endpoint: Vercel, secrets: [secret], destination: Destination.permissive }), Receiver.make({ endpoint: Vercel, secrets: [secret] })]);
        const vercelEvent = { id: 'uev_1', type: 'deployment.created', createdAt: DateTime.makeUnsafe(1_700_000_000_000), payload: { deploymentId: 'dpl_1' } };
        const vercelBytes = yield* Vercel.encode(vercelEvent);
        const vercelVerified = yield* vercelReceiver.verify(yield* vercelSender.sign('ignored', vercelBytes), vercelBytes);
        const staleVercelBytes = yield* Vercel.encode({ ...vercelEvent, createdAt: DateTime.makeUnsafe(1_700_000_000_000 - 400_000) });
        assert.strictEqual(vercelVerified.id, 'uev_1');
        assert.strictEqual(yield* outcome(vercelReceiver.verify(yield* vercelSender.sign('ignored', staleVercelBytes), staleVercelBytes)), 'Stale');

        const [stripeSender, stripeReceiver, paddleSender, paddleReceiver, dopplerSender, dopplerReceiver] = yield* Effect.all([
            Sender.make({ endpoint: Stripe, secrets: [secret], destination: Destination.permissive }),
            Receiver.make({ endpoint: Stripe, secrets: [secret] }),
            Sender.make({ endpoint: Paddle, secrets: [secret], destination: Destination.permissive }),
            Receiver.make({ endpoint: Paddle, secrets: [secret] }),
            Sender.make({ endpoint: Doppler, secrets: [secret], destination: Destination.permissive }),
            Receiver.make({ endpoint: Doppler, secrets: [secret] }),
        ]);
        const stripeBytes = yield* Stripe.encode({ id: 'evt_stripe_1', object: 'event', api_version: '2026-01-01', created: DateTime.makeUnsafe(1_700_000_000_000), data: { object: { id: 'pi_1' } }, livemode: false, pending_webhooks: 1, request: null, type: 'payment_intent.succeeded' });
        const paddleBytes = yield* Paddle.encode({ event_id: 'evt_paddle_1', event_type: 'transaction.completed', occurred_at: DateTime.makeUnsafe(1_700_000_000_000), notification_id: 'ntf_1', data: { id: 'txn_1' } });
        const dopplerBytes = yield* Doppler.encode({
            type: 'config.secrets.update',
            config: { name: 'prd', root: true, locked: false, initial_fetch_at: null, last_fetch_at: null, created_at: DateTime.makeUnsafe(1_700_000_000_000), environment: 'prd', project: 'app', slug: 'slug' },
            project: { id: 'app', slug: 'app', name: 'App', description: null, created_at: DateTime.makeUnsafe(1_700_000_000_000) },
            workplace: { id: 'wp_1', name: 'Workspace' },
            diff: { added: ['NEW_KEY'], removed: [], updated: [] },
        });
        const paddleHeaders = yield* paddleSender.sign('p', paddleBytes);
        const [stripeVerified, paddleVerified, dopplerVerified] = yield* Effect.all([stripeReceiver.verify(yield* stripeSender.sign('s', stripeBytes), stripeBytes), paddleReceiver.verify(paddleHeaders, paddleBytes), dopplerReceiver.verify(yield* dopplerSender.sign('d', dopplerBytes), dopplerBytes)]);
        yield* TestClock.adjust('6 seconds');
        const paddleStale = yield* outcome(paddleReceiver.verify(paddleHeaders, paddleBytes));
        assert.deepStrictEqual([stripeVerified.id, DateTime.toEpochSeconds(stripeVerified.event.created), paddleVerified.id, paddleStale, Doppler.eventTypeOf(dopplerVerified.event)], ['evt_stripe_1', 1_700_000_000, 'evt_paddle_1', 'Stale', Option.some('config.secrets.update')]);
    }, Effect.provide(layer)),
);
