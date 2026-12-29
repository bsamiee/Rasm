import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { MessageSignature } from '@rasm/http/message/signature';
import { EgressPolicy } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { GitHub } from '@rasm/webhooks/providers/github';
import { HeaderScheme } from '@rasm/webhooks/signing/header-scheme';
import { Array, Deferred, Effect, Fiber, Layer, Number, Redacted, Ref, Result, Schema, Struct, Tracer } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { CircuitBreaker } from 'effect/persistence';
import { TestClock } from 'effect/testing';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [FIXTURES] ------------------------------------------------------------------------

const first = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
const second = Redacted.make('whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD');
const privateKey = Redacted.make('whsk_nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A=');
const publicKey = Redacted.make('whpk_11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=');
const orders = Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.Struct({ type: Schema.NonEmptyString }), eventType: Struct.get('type'), idPrefix: 'evt_' });
const order = { event: { type: 'order.created' } };
const services = Layer.merge(layer, FetchHttpClient.layer);

const answering = (status: number, headers?: Record<string, string>) => HttpRouter.add('*', '/', HttpServerResponse.empty({ status, headers }));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [REQUESTS]

it.effect(
    'builds a signed POST under a generated id, its origin and the headers of the delivery',
    Effect.fnUntraced(function* () {
        const sender = yield* orders.sender({ secrets: [first], origin: 'Events.Sender.Example.' });
        const { method, headers, body } = yield* sender.request({ url: 'https://hooks.test/in' }, { ...order, headers: { 'x-tenant': 't1' } });
        assert.deepInclude(headers, { 'content-type': 'application/json', 'webhook-request-origin': 'events.sender.example', 'x-tenant': 't1' });
        assert.match(headers['webhook-id'] ?? '', /^evt_[\da-f]{8}-[\da-f]{4}-7[\da-f]{3}-/v);
        assert.deepStrictEqual([method, body._tag === 'Uint8Array' && new TextDecoder().decode(body.body)], ['POST', '{"type":"order.created"}']);
    }, Effect.provide(services)),
);

it.effect(
    'hands out the id of a message before its first attempt, so two processes send one message',
    Effect.fnUntraced(function* () {
        const deliveryIds = yield* Ref.make<readonly string[]>([]);
        const url = yield* serve(orders.layerReceiver({ path: '/', secrets: [first], handle: ({ id }) => Ref.update(deliveryIds, Array.append(id)) }));
        const open = orders.sender({ secrets: Effect.succeed([first] as const), egress: EgressPolicy.permissive });
        const senders = yield* Effect.all([open, open]);
        const id = yield* senders[0].generateId();
        yield* Effect.forEach(senders, (sender) => sender.deliver({ url }, { ...order, id }));
        assert.match(id, /^evt_/v);
        assert.deepStrictEqual(yield* Ref.get(deliveryIds), [id, id]);
    }, Effect.provide(services)),
);

it.effect(
    'refuses to sign with a key that only verifies',
    Effect.fnUntraced(function* () {
        assert.strictEqual(yield* outcome(orders.sender({ secrets: [publicKey] })), 'InvalidKey');
    }, Effect.provide(services)),
);

// --- [DELIVERY]

it.effect.each([
    { status: 299, answer: 'accepted' },
    { status: 302, answer: 'StatusCodeError' },
    { status: 500, answer: 'StatusCodeError' },
])(
    'reports a delivery answered $status as $answer and follows no redirect',
    Effect.fnUntraced(function* ({ status, answer }) {
        const url = yield* serve(Layer.merge(answering(status, { location: '/elsewhere' }), HttpRouter.add('*', '/elsewhere', HttpServerResponse.empty({ status: 204 }))));
        const sender = yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive });
        const result = yield* sender.deliver({ url }, order).pipe(
            Effect.map((response) => ['accepted', response.status] as const),
            Effect.catchReason('HttpClientError', 'StatusCodeError', ({ _tag, response }) => Effect.succeed([_tag, response.status] as const)),
        );
        assert.deepStrictEqual<unknown>(result, [answer, status]);
    }, Effect.provide(services)),
);

it.effect(
    'signs each retry afresh, so a receiver accepts the one that comes after its tolerance',
    Effect.fnUntraced(function* () {
        const accepted = yield* Ref.make<readonly string[]>([]);
        const url = yield* serve(
            orders.layerReceiver({
                path: '/',
                secrets: [first],
                handle: ({ id }) =>
                    Ref.updateAndGet(accepted, Array.append(id)).pipe(
                        Effect.tap(TestClock.adjust('10 minutes')),
                        Effect.map(({ length }) => HttpServerResponse.empty({ status: length === 2 ? 204 : 503 })),
                    ),
            }),
        );
        const sender = (yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive, timeout: '1 hour' })).transformClient(HttpClient.retryTransient({ times: 2 }));
        const { status } = yield* sender.deliver({ url }, { ...order, id: 'msg_retry' });
        assert.deepStrictEqual([status, yield* Ref.get(accepted)], [204, ['msg_retry', 'msg_retry']]);
    }, Effect.provide(services)),
);

it.effect(
    'shares one transformed client between its deliveries and its subscribers',
    Effect.fnUntraced(
        function* () {
            const calls = yield* Ref.make(0);
            const url = yield* serve(HttpRouter.add('POST', '/', calls.pipe(Ref.update(Number.increment), Effect.as(HttpServerResponse.empty({ status: 503 })))));
            const breaker = yield* CircuitBreaker.make({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '30 seconds' });
            const sender = (yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive })).transformClient(HttpClient.withCircuitBreaker({ breaker }));
            const outcomes = [
                yield* outcome(sender.deliver({ url }, order)),
                yield* outcome(sender.deliver({ url }, order)),
                ...(yield* sender.fanOut([{ url, secrets: [second] }], order)).outcomes.map(({ outcome: result }) => Result.match(result, { onFailure: (failure) => failure._tag, onSuccess: () => 'accepted' })),
            ];
            assert.deepStrictEqual([outcomes, yield* Ref.get(calls)], [['StatusCodeError', 'CircuitOpen', 'CircuitBreakerError'], 1]);
        },
        Effect.provide([services, CircuitBreaker.layerStoreMemory()]),
    ),
);

it.effect(
    'ends an attempt no one answers at its timeout',
    Effect.fnUntraced(function* () {
        const received = yield* Deferred.make<void>();
        const url = yield* serve(HttpRouter.add('POST', '/', Effect.andThen(Deferred.succeed(received, undefined), Effect.interruptible(Effect.never))));
        const sender = yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive, timeout: '5 seconds' });
        const pending = yield* Effect.forkChild(outcome(sender.deliver({ url }, order)));
        yield* Deferred.await(received);
        yield* TestClock.adjust('4999 millis');
        assert.isUndefined(pending.pollUnsafe());
        yield* TestClock.adjust('1 milli');
        assert.strictEqual(yield* Fiber.join(pending), 'TransportError');
    }, Effect.provide(services)),
);

it.effect(
    'sends to a destination under its own secret, header, reach and deadline, wider than those of its sender',
    Effect.fnUntraced(function* () {
        const tenants = yield* Ref.make<readonly (string | undefined)[]>([]);
        const handle = () => HttpServerRequest.HttpServerRequest.use(({ headers }) => Ref.update(tenants, Array.append(headers['x-tenant']))).pipe(Effect.andThen(TestClock.adjust('1 minute')));
        const url = yield* serve(orders.layerReceiver({ path: '/', secrets: [second], handle }));
        const sender = yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive, timeout: '5 seconds' });
        const destination = { url, secrets: [second] as const, headers: { 'x-tenant': 't1' }, timeout: '2 minutes' } as const;
        const publicSender = yield* orders.sender({ secrets: [first] });
        const outcomes = yield* Effect.forEach(
            [sender.deliver(destination, order), sender.deliver({ ...destination, secrets: undefined }, order), sender.deliver({ ...destination, timeout: undefined }, order), publicSender.deliver(destination, order), publicSender.deliver({ ...destination, egress: EgressPolicy.permissive }, order)],
            (delivery) => outcome(delivery),
        );
        assert.deepStrictEqual(
            [outcomes, yield* Ref.get(tenants)],
            [
                ['accepted', 'StatusCodeError', 'TransportError', 'InvalidUrlError', 'accepted'],
                ['t1', 't1', 't1'],
            ],
        );
    }, Effect.provide(services)),
);

it.effect(
    'runs the handler of a receiver in the trace of whoever sent the delivery',
    Effect.fnUntraced(
        function* () {
            const traces = yield* Ref.make<readonly string[]>([]);
            const url = yield* serve(orders.layerReceiver({ path: '/', secrets: [first], handle: () => Effect.flatMap(Effect.orDie(Effect.currentSpan), ({ traceId }) => Ref.update(traces, Array.append(traceId))) }));
            const sender = yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive });
            const place = Effect.andThen(sender.deliver({ url }, order), Effect.orDie(Effect.currentSpan));
            const { traceId } = yield* Effect.withSpan(place, 'place order');
            assert.deepStrictEqual(yield* Ref.get(traces), [traceId]);
        },
        Effect.provide(services),
        Effect.provideService(Tracer.Tracer, Tracer.make({ span: (options) => Tracer.nativeTracer.span(options) })),
    ),
);

it.effect(
    'fans out one message under one id to the subscribers of its event type, each under its own secret, past one that fails',
    Effect.fnUntraced(function* () {
        const deliveryLog = yield* Ref.make<readonly (readonly [path: string, id: string])[]>([]);
        const receives = (path: HttpRouter.PathInput, secret: typeof first, status = 204) => orders.layerReceiver({ path, secrets: [secret], handle: ({ id }) => Ref.update(deliveryLog, Array.append([path, id] as const)).pipe(Effect.as(HttpServerResponse.empty({ status }))) });
        const base = yield* serve(Layer.mergeAll(receives('/shared', first), receives('/own', second), receives('/broken', first, 500), receives('/other', first)));
        const sender = yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive });
        const subscribers = [
            { name: 'shared', url: new URL('/shared', base), eventTypes: ['order.created'] },
            { name: 'own', url: new URL('/own', base), eventTypes: ['order.created'], secrets: [second] as const },
            { name: 'other', url: new URL('/other', base), eventTypes: ['order.cancelled'] },
            { name: 'broken', url: new URL('/broken', base) },
        ];
        const { id: messageId, outcomes } = yield* sender.fanOut(subscribers, order, { concurrency: 1 });
        assert.deepStrictEqual(
            outcomes.map(({ subscriber, outcome: result }) => [subscriber.name, Result.isSuccess(result)]),
            [
                ['shared', true],
                ['own', true],
                ['broken', false],
            ],
        );
        const deliveries = yield* Ref.get(deliveryLog);
        assert.deepStrictEqual(deliveries, [
            ['/shared', messageId],
            ['/own', messageId],
            ['/broken', messageId],
        ]);
        assert.strictEqual(yield* outcome(sender.fanOut(subscribers, { event: { type: '' } })), 'SchemaError');
        assert.deepStrictEqual(yield* Ref.get(deliveryLog), deliveries);
    }, Effect.provide(services)),
);

// --- [DESTINATIONS]

it.effect(
    'sends nothing to a destination its egress policy refuses',
    Effect.fnUntraced(function* () {
        const url = yield* serve(HttpRouter.add('POST', '/', Effect.die('refused destination was called')));
        const sender = yield* orders.sender({ secrets: [first] });
        assert.strictEqual(yield* outcome(sender.deliver({ url }, order)), 'InvalidUrlError');
    }, Effect.provide(services)),
);

it.effect(
    'signs an allowed redirect for its own RFC 9421 target and checks it against the policy',
    Effect.fnUntraced(function* () {
        const keys = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const partner = Endpoint.make({ scheme: MessageSignature.make({ algorithm: 'ed25519' }), payload: Schema.Json });
        const secrets = [{ keyid: 'k1', key: keys.publicKey }] as const;
        const redirectTo = (location: string) => () => Effect.succeed(HttpServerResponse.empty({ status: 307, headers: { location } }));
        const base = yield* serve(Layer.mergeAll(partner.layerReceiver({ path: '/first', secrets, handle: redirectTo('/last') }), partner.layerReceiver({ path: '/last', secrets, handle: () => Effect.void }), partner.layerReceiver({ path: '/away', secrets, handle: redirectTo('http://unlisted.example/') })));
        const sender = yield* partner.sender({ secrets: [{ keyid: 'k1', key: keys.privateKey }], egress: EgressPolicy.make({ protocols: ['http:'], allowPrivate: true, hosts: [base.hostname], redirects: 1 }) });
        assert.deepStrictEqual(yield* Effect.forEach(['/first', '/away'], (path) => outcome(sender.deliver({ url: new URL(path, base) }, { event: 1 }))), ['accepted', 'InvalidUrlError']);
    }, Effect.provide(services)),
);

// --- [CHALLENGES]

it.effect.each([
    { version: 'v1', endpoint: orders, signing: first, verifying: first },
    { version: 'own v1', endpoint: orders, signing: first, destinationSecret: second, verifying: second },
    { version: 'v2a', endpoint: Endpoint.make({ ...orders, scheme: HeaderScheme.standardAsymmetric('endpoint-123') }), signing: privateKey, verifying: publicKey },
])(
    'has an endpoint prove its $version secret and hands no delivery on',
    Effect.fnUntraced(function* ({ endpoint, signing, destinationSecret, verifying }) {
        const url = yield* serve(endpoint.layerReceiver({ path: '/', secrets: [verifying], handle: () => Effect.die('challenge reached the handler') }));
        yield* (yield* endpoint.sender({ secrets: [signing], egress: EgressPolicy.permissive })).verifyEndpoint({ url, secrets: destinationSecret && [destinationSecret] });
    }, Effect.provide(services)),
);

it.effect.each([
    { label: 'a wrong answer', headers: { 'webhook-challenge-response': 'v1,wrong' }, refusal: 'Mismatch' },
    { label: 'no answer', headers: {}, refusal: 'Unsigned' },
])(
    'refuses an endpoint giving $label',
    Effect.fnUntraced(function* ({ headers, refusal }) {
        const url = yield* serve(answering(204, headers));
        const sender = yield* orders.sender({ secrets: [first], egress: EgressPolicy.permissive });
        assert.strictEqual(yield* outcome(sender.verifyEndpoint({ url })), refusal);
    }, Effect.provide(services)),
);

it.effect(
    'challenges no endpoint under a scheme that defines no challenge',
    Effect.fnUntraced(function* () {
        const sender = yield* GitHub.sender({ secrets: [first], egress: EgressPolicy.permissive });
        assert.strictEqual(yield* outcome(sender.verifyEndpoint({ url: 'https://hooks.test/in' })), 'IllegalArgumentError');
    }, Effect.provide(services)),
);
