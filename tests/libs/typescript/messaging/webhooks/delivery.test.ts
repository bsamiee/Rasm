import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { MessageSignature } from '@rasm/http/message/signature';
import { Egress } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Clock, Context, Effect, Fiber, Function, Layer, Metric, Option, Record, Redacted, Ref, Result, Schedule, Schema } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { DeliveryFixture } from '#/delivery-fixture';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport } = DeliveryFixture;

// --- [MODELS] --------------------------------------------------------------------------

const Counted = Schema.Struct({ count: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tenantSecrets: Readonly<Record<string, readonly [Redacted.Redacted<string>]>> = {
    t1: [Redacted.make(Fixture.vectors.standard.secret)],
    t2: [Redacted.make(Fixture.vectors.standard.foreign)],
};

const deliveryOutcome = <E>(result: Result.Result<HttpClientResponse.HttpClientResponse, E>) =>
    Result.match(result, {
        onSuccess: ({ status }) => ['Delivered', status],
        onFailure: (error) => (HttpClientError.isHttpClientError(error) ? [error.reason._tag, error.response?.status] : error),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { status: 299, early: 1, attempts: 1, outcome: ['Delivered', 299], timestamps: ['0'] },
    { status: 300, early: 1, attempts: 1, outcome: ['StatusCodeError', 300], timestamps: ['0'] },
    { status: 404, early: 1, attempts: 1, outcome: ['StatusCodeError', 404], timestamps: ['0'] },
    { status: 429, early: 2, attempts: 3, outcome: ['StatusCodeError', 429], timestamps: ['0', '120', '240'] },
    { status: 503, early: 2, attempts: 3, outcome: ['StatusCodeError', 503], timestamps: ['0', '120', '240'] },
])(
    'sends a delivery answered $status $attempts times with fresh timestamps after its retry-after delays',
    Effect.fnUntraced(function* ({ status, early, attempts, outcome, timestamps }) {
        const [{ sender, receiver }, seen] = yield* Effect.all([Fixture.makePair(Scheme.standard, Fixture.vectors.standard.secret), Ref.make(Array.empty<string>())]);
        const app = Effect.gen(function* () {
            const incoming = yield* HttpServerRequest.HttpServerRequest;
            const delivery = yield* receiver.verify(incoming);
            assert.deepStrictEqual(delivery, { id: Fixture.vectors.standard.id, event: { test: 1 }, queryAuth: false });
            yield* Ref.update(seen, Array.append(Option.getOrElse(Headers.get(incoming.headers, 'webhook-timestamp'), Function.constant(''))));
            return HttpServerResponse.empty({ status, headers: { location: url, 'retry-after': '120' } });
        });
        const retry: Schedule.Schedule<number, HttpClientError.HttpClientError> = Schedule.recurs(2).pipe(Schedule.while(HttpClient.retryAfterAtMost('5 minutes')));
        const sending = yield* sender.deliver(url, { id: Fixture.vectors.standard.id, event: { test: 1 } }, { retry }).pipe(Effect.result, Effect.provide(transport(app)), Effect.forkChild);
        yield* TestClock.adjust('239 seconds');
        const before = (yield* Ref.get(seen)).length;
        yield* TestClock.adjust('1 second');
        const recorded = yield* Ref.get(seen);
        assert.deepStrictEqual([deliveryOutcome(yield* Fiber.join(sending)), before, recorded.length, recorded], [outcome, early, attempts, timestamps]);
    }, Effect.provide(layer)),
);

it.effect(
    'builds a signed JSON POST request and verifies over toWebHandler for both Standard Webhooks and RFC 9421',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* Fixture.makePair(Scheme.standard, Fixture.vectors.standard.secret);
        const built = yield* sender.buildRequest(url, { id: Fixture.vectors.standard.id, event: { test: 1 } });
        assert.strictEqual(built.method, 'POST');
        assert.strictEqual(Option.getOrUndefined(Headers.get(built.headers, 'content-type')), 'application/json');
        const webHandler = yield* receiver.toWebHandler(({ id, event }) => Effect.succeed(HttpServerResponse.jsonUnsafe({ ok: true, id, event })));
        const response = yield* HttpClientRequest.toWeb(built).pipe(Effect.flatMap((request) => Effect.promise(() => webHandler(request))));
        assert.strictEqual(response.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => response.json()), { ok: true, id: Fixture.vectors.standard.id, event: { test: 1 } });
        const sigService = yield* Signature.Signature;
        const kp = yield* sigService.generateKeyPair(Signature.ed25519);
        const rfcEndpoint = Fixture.makeEndpoint(MessageSignature.make({ algorithm: 'ed25519' }));
        const [rfcSender, rfcReceiver] = yield* Effect.all([Sender.make({ endpoint: rfcEndpoint, secrets: [{ keyid: 'k1', key: kp.privateKey }], egress: Egress.permissive }), Receiver.make({ endpoint: rfcEndpoint, secrets: [{ keyid: 'k1', key: kp.publicKey }] })]);
        const rfcReq = yield* rfcSender.buildRequest(url, { id: 'rfc_1', event: { signed: true } });
        const rfcHandler = yield* rfcReceiver.toWebHandler(({ event }) => Effect.succeed(HttpServerResponse.jsonUnsafe(event)));
        const rfcRes = yield* HttpClientRequest.toWeb(rfcReq).pipe(Effect.flatMap((request) => Effect.promise(() => rfcHandler(request))));
        assert.strictEqual(rfcRes.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => rfcRes.json()), { signed: true });
    }, Effect.provide(layer)),
);

it.effect(
    'supports dynamic resolveSecrets, Receiver.router, and OTel metrics',
    Effect.fnUntraced(function* () {
        const metricsLayer = Layer.succeed(Metric.MetricRegistry, new Map());
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Counted, tolerance: Fixture.tolerance });
        const [sender1, sender2, seen] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive }),
            Sender.make({ endpoint, secrets: [Redacted.make(Fixture.vectors.standard.foreign)], egress: Egress.permissive }),
            Ref.make(Array.empty<string>()),
        ]);
        const routerLayer = Receiver.layerRouter(
            [
                Receiver.mount(endpoint, {
                    path: '/events',
                    resolveSecrets: (headers) =>
                        Headers.get(headers, 'x-tenant').pipe(
                            Option.flatMap((tenant) => Record.get(tenantSecrets, tenant)),
                            Effect.fromOption,
                        ),
                    handle: ({ id, event }) => (event.count < 0 ? Effect.fail('boom') : Ref.update(seen, Array.append(`${id}:${event.count}`))),
                }),
            ],
            { prefix: '/webhooks' },
        );
        const requestContext = Context.make(Clock.Clock, yield* Clock.Clock);
        const served = HttpRouter.toWebHandler(routerLayer.pipe(Layer.provideMerge(Layer.mergeAll(layer, metricsLayer))));
        yield* Effect.addFinalizer(() => Effect.promise(served.dispose));
        const client = FetchHttpClient.layer.pipe(Layer.provide(Layer.succeed(FetchHttpClient.Fetch, (input, init) => served.handler(new Request(input, init), requestContext))));
        const statuses = yield* Effect.forEach(
            [
                { sender: sender1, tenant: 't1', id: 'msg_1', count: 10 },
                { sender: sender1, tenant: 't1', id: 'msg_1', count: 10 },
                { sender: sender2, tenant: 't2', id: 'msg_2', count: -1 },
                { sender: sender2, tenant: 't2', id: 'msg_2', count: 20 },
            ],
            ({ sender, tenant, id, count }) => sender.deliver('https://hooks.test/webhooks/events', { id, event: { count } }).pipe(Effect.updateService(HttpClient.HttpClient, HttpClient.mapRequest(HttpClientRequest.setHeader('x-tenant', tenant))), Effect.provide(client), Effect.result, Effect.map(deliveryOutcome)),
        ).pipe(Effect.provide(metricsLayer));
        const [consumed, sentOk, sentFailed] = yield* Effect.all([
            Receiver.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'receive' }), Metric.value),
            Sender.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send' }), Metric.value),
            Sender.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send', 'error.type': 'HttpClientError' }), Metric.value),
        ]).pipe(Effect.provide(metricsLayer));
        assert.deepStrictEqual(statuses, [
            ['Delivered', 204],
            ['Delivered', 204],
            ['StatusCodeError', 500],
            ['Delivered', 204],
        ]);
        assert.deepStrictEqual(yield* Ref.get(seen), ['msg_1:10', 'msg_1:10', 'msg_2:20']);
        assert.deepStrictEqual([consumed.count, sentOk.count, sentFailed.count], [4, 3, 1]);
    }, Effect.provide(layer)),
);

it.effect(
    'broadcasts events with eventTypes filtering, failure isolation, and per-subscriber secrets',
    Effect.fnUntraced(function* () {
        const [fanoutSender, defaultReceiver, customReceiver, seen] = yield* Effect.all([
            Sender.make({ endpoint: DeliveryFixture.endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)], egress: Egress.permissive }),
            Receiver.make({ endpoint: DeliveryFixture.endpoint, secrets: [Redacted.make(Fixture.vectors.standard.secret)] }),
            Receiver.make({ endpoint: DeliveryFixture.endpoint, secrets: [Redacted.make(Fixture.vectors.standard.foreign)] }),
            Ref.make(Array.empty<string>()),
        ]);
        const fanoutApp = HttpServerRequest.HttpServerRequest.pipe(
            Effect.flatMap((req) =>
                req.url.includes('/fail')
                    ? Effect.succeed(HttpServerResponse.empty({ status: 500 }))
                    : Effect.all([Fixture.outcome((req.url.includes('/custom') ? customReceiver : defaultReceiver).verify(req)), Fixture.outcome((req.url.includes('/custom') ? defaultReceiver : customReceiver).verify(req))]).pipe(
                          Effect.tap(([primary, secondary]) => Effect.sync(() => assert.deepStrictEqual([primary, secondary], ['verified', 'Mismatch']))),
                          Effect.andThen(Ref.update(seen, Array.append(req.url))),
                          Effect.as(HttpServerResponse.empty()),
                      ),
            ),
        );
        const outcomes = yield* fanoutSender
            .broadcast(
                [
                    { id: 'sub-created', url: 'https://hooks.test/ok', eventTypes: ['order.created'] },
                    { id: 'sub-custom', url: 'https://hooks.test/custom', eventTypes: ['order.created'], secrets: [Redacted.make(Fixture.vectors.standard.foreign)] },
                    { id: 'sub-cancelled', url: 'https://hooks.test/skip', eventTypes: ['order.cancelled'] },
                    { id: 'sub-broken', url: 'https://hooks.test/fail' },
                ],
                { type: 'order.created', id: 'o4' },
                { concurrency: 2 },
            )
            .pipe(Effect.provide(transport(fanoutApp)));
        assert.deepStrictEqual(
            outcomes.map(({ subscriberId, outcome }) => [subscriberId, deliveryOutcome(outcome)]),
            [
                ['sub-created', ['Delivered', 204]],
                ['sub-custom', ['Delivered', 204]],
                ['sub-broken', ['StatusCodeError', 500]],
            ],
        );
        assert.deepStrictEqual((yield* Ref.get(seen)).toSorted(), ['/custom', '/ok']);
    }, Effect.provide(layer)),
);
