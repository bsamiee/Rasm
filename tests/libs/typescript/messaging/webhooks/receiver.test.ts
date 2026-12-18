import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Clock, Context, Duration, Effect, Function, Layer, Metric, Option, Record, Redacted, Ref, Result, Schema, Struct } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientError, HttpClientRequest, type HttpClientResponse, HttpRouter, HttpServerRequest, ProblemDetails } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport, send } = DeliveryFixture;
const second = Duration.toMillis('1 second');
const bodyDigest = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
const clocks = { early: -Duration.toMillis(Fixture.tolerance) - second, soon: -Duration.toMillis(Fixture.tolerance), edge: Duration.toMillis(Fixture.tolerance), late: Duration.toMillis(Fixture.tolerance) + second };
const origin = 'events.sender.example';
const token = Redacted.make('ce-bearer-token');
const cloudEventPayload = Fixture.encoder.encode('{"specversion":"1.0","id":"ce-1","source":"https://events.sender.example/orders","type":"com.example.order.created","data":{"total":42}}');

// --- [MODELS] --------------------------------------------------------------------------

const Counted = Schema.Struct({ count: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const tenantSecrets: Readonly<Record<string, readonly [Redacted.Redacted<string>]>> = { t1: [Redacted.make(Fixture.vectors.standard.secret)], t2: [Redacted.make(Fixture.vectors.standard.foreign)] };

const deliveryOutcome = <E>(result: Result.Result<HttpClientResponse.HttpClientResponse, E>) => Result.match(result, { onSuccess: ({ status }) => ['Delivered', status], onFailure: (error) => (HttpClientError.isHttpClientError(error) ? [error.reason._tag, error.response?.status] : error) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(['standard', 'binary', 'tailscale', 'github'] as const)(
    'accepts the timestamp of scheme row %s at the tolerance in either direction and refuses one a second past it',
    Effect.fnUntraced(function* (row) {
        const { scheme, secret, id, at, bytes, accepted, late } = Fixture.vectors[row];
        const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
        const signedAt = Duration.toMillis(Duration.seconds(at));
        const signed = yield* Effect.andThen(TestClock.setTime(signedAt), sender.sign(Fixture.post(bytes), id));
        const results = yield* Effect.all(Record.map(clocks, (offset) => Effect.andThen(TestClock.setTime(signedAt + offset), Fixture.verdict(receiver, signed))));
        assert.deepStrictEqual(results, { early: late, soon: accepted, edge: accepted, late });
    }, Effect.provide(layer)),
);

it.effect.each([Scheme.standard, Scheme.stripe])(
    'accepts either secret of a sender signing with two in the $signatureHeader header syntax',
    Effect.fnUntraced(function* (scheme) {
        const { id, bytes, secret, foreign } = Fixture.vectors.standard;
        const [bothSender, singleSender, bothReceiver, former, latter, mixed, stranger] = yield* Effect.all([
            Fixture.makeSender(scheme, secret, foreign),
            Fixture.makeSender(scheme, secret),
            Fixture.makeReceiver(scheme, secret, foreign),
            Fixture.makeReceiver(scheme, secret),
            Fixture.makeReceiver(scheme, foreign),
            Fixture.makeReceiver(scheme, Fixture.vectors.svix.secret, foreign),
            Fixture.makeReceiver(scheme, Fixture.vectors.svix.secret),
        ]);
        const [doubled, single] = yield* Effect.all([bothSender.sign(Fixture.post(bytes), id), singleSender.sign(Fixture.post(bytes), id)]);
        const results = yield* Effect.all([Fixture.verdict(former, doubled), Fixture.verdict(latter, doubled), Fixture.verdict(mixed, doubled), Fixture.verdict(bothReceiver, single), Fixture.verdict(stranger, doubled), Fixture.verdict(latter, single)]);
        assert.deepStrictEqual(results, ['verified', 'verified', 'verified', 'verified', 'Mismatch', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'verifies with a public key and refuses constructing a Sender with a verify-only public key',
    Effect.fnUntraced(function* () {
        const { id, bytes, secret } = Fixture.vectors.standard;
        const [signer, verifier, shared, refusedSender] = yield* Effect.all([
            Fixture.makeSender(Scheme.standard, Fixture.vectors.ed25519.secret),
            Fixture.makeReceiver(Scheme.standard, Fixture.vectors.ed25519.public),
            Fixture.makeReceiver(Scheme.standard, secret),
            Effect.match(Fixture.makeSender(Scheme.standard, Fixture.vectors.ed25519.public), { onSuccess: Function.constant('built'), onFailure: ({ _tag }) => _tag }),
        ]);
        const signed = yield* signer.sign(Fixture.post(bytes), id);
        const [verified, mismatched] = yield* Effect.all([Fixture.verdict(verifier, signed), Fixture.verdict(shared, signed)]);
        assert.deepStrictEqual([verified, refusedSender, mismatched], ['verified', 'IllegalArgumentError', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'standard', scheme: Scheme.standard, change: HttpClientRequest.setHeader('webhook-id', 'replayed'), expected: [Fixture.vectors.standard.id, Fixture.vectors.standard.id, 'Mismatch'] },
    { label: 'github', scheme: Scheme.github, change: HttpClientRequest.setHeader('x-github-delivery', 'replayed'), expected: [bodyDigest, bodyDigest, bodyDigest] },
    { label: 'tailscale', scheme: Scheme.tailscale, change: Function.identity, expected: [bodyDigest, bodyDigest, bodyDigest] },
])(
    'keys a $label delivery by its signed id or body SHA-256',
    Effect.fnUntraced(function* ({ scheme, change, expected }) {
        const { id, bytes, secret } = Fixture.vectors.standard;
        const { sender, receiver } = yield* Fixture.makePair(scheme, secret);
        const [initial, repeated] = yield* Effect.all([sender.sign(Fixture.post(bytes), id), Effect.andThen(TestClock.adjust('1 minute'), sender.sign(Fixture.post(bytes), id))]);
        const keys = yield* Effect.forEach([initial, repeated, change(initial)], (signed) => receiver.verify(HttpServerRequest.fromClientRequest(signed)).pipe(Effect.unwrapReason('HttpSecurityError'), Effect.match({ onSuccess: Struct.get('id'), onFailure: Struct.get('_tag') })));
        assert.deepStrictEqual(keys, expected);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'signed nonce', scheme: Scheme.standard, expected: 'signed-id' },
    { label: 'payload id', scheme: Scheme.github, expected: 'payload-id' },
])(
    'prefers the $label over the body digest when identifying a delivery',
    Effect.fnUntraced(function* ({ scheme, expected }) {
        const endpoint = Endpoint.make({ protocol: scheme, payload: Schema.Struct({ id: Schema.String }), deliveryId: Struct.get('id') });
        const secret = Redacted.make(Fixture.vectors.standard.secret);
        const sender = yield* Sender.make({ endpoint, secrets: [secret], egress: Egress.permissive });
        const receiver = yield* Receiver.make({ endpoint, secrets: [secret] });
        const request = yield* sender.buildRequest(Fixture.url, { id: 'signed-id', event: { id: 'payload-id' } });
        const delivery = yield* receiver.verify(HttpServerRequest.fromClientRequest(request));
        assert.strictEqual(delivery.id, expected);
    }, Effect.provide(layer)),
);

it.effect(
    'returns an RFC 9457 Unauthorized problem for an unsigned Tailscale delivery without dispatch',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: Tailscale, secrets: [Redacted.make(Fixture.vectors.tailscale.secret)] });
        const client = transport(receiver.receive(() => Effect.die('unsigned requests must not dispatch')));
        const response = yield* Fixture.post(Fixture.vectors.tailscale.bytes, url).pipe(HttpClient.execute, Effect.provide(client));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'content-type'), yield* response.json], [401, Option.some(ProblemDetails.contentType), { type: ProblemDetails.blankType, status: 401, title: 'Unauthorized' }]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'malformed JSON', bytes: Fixture.encoder.encode('not JSON'), limit: '1 MiB', media: 'application/json', status: 400 },
    { label: 'body over limit', bytes: Fixture.vectors.tailscale.bytes, limit: '64 B', media: 'application/json', status: 413 },
] as const)(
    'rejects Tailscale $label with $status before invoking the handler',
    Effect.fnUntraced(function* ({ bytes, limit, media, status }) {
        const secret = Redacted.make(Fixture.vectors.tailscale.secret);
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Tailscale, secrets: [secret], egress: Egress.permissive }), Receiver.make({ endpoint: Tailscale.with({ maxBodySize: limit }), secrets: [secret] })]);
        const client = transport(receiver.receive(() => Effect.die('refused request reached the handler')));
        const request = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(bytes, media));
        const outgoing = yield* sender.sign(request, 'derived');
        const response = yield* outgoing.pipe(HttpClient.execute, Effect.provide(client));
        assert.strictEqual(response.status, status);
    }, Effect.provide(layer)),
);

it.effect(
    'reports unsupported media as an RFC 9457 problem',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: Tailscale, secrets: [Redacted.make(Fixture.vectors.tailscale.secret)] });
        const request = HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(Fixture.vectors.tailscale.bytes, 'text/plain'));
        const response = yield* request.pipe(HttpClient.execute, Effect.provide(transport(receiver.receive(() => Effect.die('unsupported media must not dispatch')))));
        assert.strictEqual(response.status, 415);
        assert.strictEqual(Option.getOrUndefined(Headers.get(response.headers, 'content-type')), ProblemDetails.contentType);
        assert.deepInclude(yield* response.json, { type: ProblemDetails.blankType, status: 415 });
    }, Effect.provide(layer)),
);

it.effect.each([
    { requested: 'https://callbacks.example/confirmed', status: 200 },
    { requested: 'https://unlisted.example/confirmed', status: 403 },
])(
    'validates the requested callback $requested against the configured callback policy',
    Effect.fnUntraced(function* ({ requested, status }) {
        const callbacks = yield* Schema.decodeEffect(Egress)({ hosts: ['callbacks.example'] });
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin], callbacks } });
        const client = transport(receiver.receive(() => Effect.die('preflight must not dispatch')));
        const request = HttpClientRequest.options(url, { headers: { 'webhook-request-origin': origin, 'webhook-request-callback': requested } });
        assert.strictEqual(yield* request.pipe(send, Effect.provide(client)), status);
    }, Effect.provide(layer)),
);

it.effect.each([
    { required: true, originHeader: {}, status: 403 },
    { required: false, originHeader: {}, status: 204 },
    { required: false, originHeader: { 'webhook-request-origin': 'unlisted.example' }, status: 403 },
    { required: true, originHeader: { 'webhook-request-origin': origin }, status: 204 },
])(
    'applies required=$required origin policy to $originHeader',
    Effect.fnUntraced(function* ({ required, originHeader, status }) {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin], requireOriginHeader: required } });
        const client = transport(receiver.receive(() => Effect.void));
        const request = HttpClientRequest.post(url, { headers: { authorization: `Bearer ${Redacted.value(token)}`, ...originHeader } }).pipe(HttpClientRequest.bodyUint8Array(cloudEventPayload, 'application/cloudevents+json'));
        assert.strictEqual(yield* request.pipe(send, Effect.provide(client)), status);
    }, Effect.provide(layer)),
);

it.effect(
    'advertises POST and OPTIONS when a different HTTP method is used',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin] } });
        const response = yield* HttpClientRequest.get(url).pipe(HttpClient.execute, Effect.provide(transport(receiver.receive(() => Effect.die('unsupported method must not dispatch')))));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'allow')], [405, Option.some('POST, OPTIONS')]);
    }, Effect.provide(layer)),
);

it.effect(
    'marks a valid query-authenticated delivery private and dispatches its event',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin] } });
        const request = HttpClientRequest.post(`${url}?access_token=${Redacted.value(token)}`, { headers: { 'webhook-request-origin': origin } }).pipe(HttpClientRequest.bodyUint8Array(cloudEventPayload, 'application/cloudevents+json'));
        const seen = yield* Ref.make(Array.empty<readonly [string, string]>());
        const response = yield* request.pipe(HttpClient.execute, Effect.provide(transport(receiver.receive(({ id, event }) => Ref.update(seen, Array.append([id, event.type] as const))))));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'cache-control'), yield* Ref.get(seen)], [204, Option.some('private'), [['ce-1', 'com.example.order.created']]]);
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
