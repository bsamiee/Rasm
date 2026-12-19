import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { Egress } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Clock, Context, Duration, Effect, Function, Layer, Metric, Option, Record, Redacted, Ref, Schema, Struct } from 'effect';
import { Headers, HttpBody, HttpClient, HttpClientRequest, HttpRouter, HttpServerRequest, HttpServerResponse, ProblemDetails } from 'effect/http';
import { TestClock } from 'effect/testing';
import { webHandlerClient } from '#/web-handler-client';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const url = new URL('https://hooks.test/in');
const primarySecret = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
const secondarySecret = Redacted.make('whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD');
const thirdSecret = Redacted.make('whsec_plJ3nmyCDGBKInavdOK15jsl');
const ed25519Private = Redacted.make('whsk_nWGxne/9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A=');
const ed25519Public = Redacted.make('whpk_11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=');
const jsonBody = encoder.encode('{"test": 2432232314}');
const bodySha256 = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
const tailscaleBody = encoder.encode('[{"timestamp":"2022-09-21T13:37:51.658918-04:00","version":1,"type":"test","tailnet":"example.com","message":"This is a test event","data":null}]');
const tailscaleSecret = Redacted.make('tskey-webhook-kExample1CNTRL-0123456789abcdef');
const second = Duration.toMillis('1 second');
const fiveMinutes = Duration.toMillis('5 minutes');
const toleranceOffsets = { early: -fiveMinutes - second, soon: -fiveMinutes, edge: fiveMinutes, late: fiveMinutes + second };
const origin = 'events.sender.example';
const token = Redacted.make('ce-bearer-token');
const cloudEventPayload = encoder.encode('{"specversion":"1.0","id":"ce-1","source":"https://events.sender.example/orders","type":"com.example.order.created","data":{"total":42}}');
const tenantSecrets: Readonly<Record<string, readonly [Redacted.Redacted<string>]>> = { t1: [primarySecret], t2: [secondarySecret] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const postJson = (bytes: Uint8Array) => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(bytes, 'application/json'));
const plainText = Sender.make({ endpoint: Tailscale, secrets: [tailscaleSecret], egress: Egress.permissive }).pipe(Effect.flatMap((sender) => sender.sign(HttpClientRequest.post(url).pipe(HttpClientRequest.bodyUint8Array(tailscaleBody, 'text/plain')), 'id')));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { label: 'standard header timestamp', scheme: Scheme.standard },
    { label: 'tailscale entry timestamp', scheme: Scheme.tailscale },
])(
    'accepts $label at the tolerance in either direction and refuses one second past it as Stale',
    Effect.fnUntraced(function* ({ scheme }) {
        const endpoint = Endpoint.make({ protocol: scheme, payload: Schema.Json });
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [primarySecret] })]);
        const signedAt = 1_614_265_330_000;
        const signed = yield* Effect.andThen(TestClock.setTime(signedAt), sender.sign(postJson(jsonBody), 'msg_edge'));
        const results = yield* Effect.all(
            Record.map(toleranceOffsets, (offset) =>
                Effect.andThen(
                    TestClock.setTime(signedAt + offset),
                    receiver.verify(HttpServerRequest.fromClientRequest(signed)).pipe(
                        Effect.map(Function.constant('verified')),
                        Effect.catchTag('HttpSecurityError', ({ reason }) => Effect.succeed(reason._tag)),
                    ),
                ),
            ),
        );
        assert.deepStrictEqual(results, { early: 'Stale', soon: 'verified', edge: 'verified', late: 'Stale' });
    }, Effect.provide(layer)),
);

it.effect(
    'accepts a timestamp-free scheme regardless of clock skew',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.github, payload: Schema.Json });
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: Effect.succeed([primarySecret] as const) })]);
        yield* TestClock.setTime(1_614_265_330_000);
        const signed = yield* sender.sign(postJson(jsonBody), 'msg_gh');
        yield* TestClock.adjust('1 hour');
        const verified = yield* receiver.verify(HttpServerRequest.fromClientRequest(signed));
        assert.deepStrictEqual(verified.event, { test: 2_432_232_314 });
    }, Effect.provide(layer)),
);

it.effect.each([Scheme.standard, Scheme.stripe])(
    'accepts either secret of a sender signing with two in the $signatureHeader header syntax',
    Effect.fnUntraced(function* (scheme) {
        const endpoint = Endpoint.make({ protocol: scheme, payload: Schema.Json });
        const [bothSender, singleSender, bothReceiver, former, latter, mixed, stranger] = yield* Effect.all([
            Sender.make({ endpoint, secrets: [primarySecret, secondarySecret], egress: Egress.permissive }),
            Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }),
            Receiver.make({ endpoint, secrets: [primarySecret, secondarySecret] }),
            Receiver.make({ endpoint, secrets: [primarySecret] }),
            Receiver.make({ endpoint, secrets: [secondarySecret] }),
            Receiver.make({ endpoint, secrets: [thirdSecret, secondarySecret] }),
            Receiver.make({ endpoint, secrets: [thirdSecret] }),
        ]);
        const [doubled, single] = yield* Effect.all([bothSender.sign(postJson(jsonBody), 'msg_rot'), singleSender.sign(postJson(jsonBody), 'msg_rot')]);
        yield* Effect.all([former.verify(HttpServerRequest.fromClientRequest(doubled)), latter.verify(HttpServerRequest.fromClientRequest(doubled)), mixed.verify(HttpServerRequest.fromClientRequest(doubled)), bothReceiver.verify(HttpServerRequest.fromClientRequest(single))]);
        const refusals = yield* Effect.all([Effect.flip(stranger.verify(HttpServerRequest.fromClientRequest(doubled))), Effect.flip(latter.verify(HttpServerRequest.fromClientRequest(single)))]);
        assert.deepStrictEqual(
            refusals.map((error) => (error._tag === 'HttpSecurityError' ? error.reason._tag : error._tag)),
            ['Mismatch', 'Mismatch'],
        );
    }, Effect.provide(layer)),
);

it.effect(
    'verifies with a public key what its private key signed and refuses it under a shared secret',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json });
        const [signer, verifier, shared] = yield* Effect.all([Sender.make({ endpoint, secrets: [ed25519Private], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [ed25519Public] }), Receiver.make({ endpoint, secrets: [primarySecret] })]);
        const signed = HttpServerRequest.fromClientRequest(yield* signer.sign(postJson(jsonBody), 'msg_ed'));
        assert.strictEqual((yield* verifier.verify(signed)).id, 'msg_ed');
        const mismatch = yield* Effect.flip(shared.verify(signed));
        assertInstanceOf(mismatch, HttpSecurityError);
        assert.strictEqual(mismatch.reason._tag, 'Mismatch');
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'standard', scheme: Scheme.standard, change: HttpClientRequest.setHeader('webhook-id', 'replayed'), expected: ['msg_key', 'msg_key', 'Mismatch'] },
    { label: 'github', scheme: Scheme.github, change: HttpClientRequest.setHeader('x-github-delivery', 'replayed'), expected: [bodySha256, bodySha256, bodySha256] },
    { label: 'tailscale', scheme: Scheme.tailscale, change: Function.identity, expected: [bodySha256, bodySha256, bodySha256] },
])(
    'keys a $label delivery by its signed id or body SHA-256',
    Effect.fnUntraced(function* ({ scheme, change, expected }) {
        const endpoint = Endpoint.make({ protocol: scheme, payload: Schema.Json });
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [primarySecret] })]);
        const [initial, repeated] = yield* Effect.all([sender.sign(postJson(jsonBody), 'msg_key'), Effect.andThen(TestClock.adjust('1 minute'), sender.sign(postJson(jsonBody), 'msg_key'))]);
        const keys = yield* Effect.forEach([initial, repeated, change(initial)], (signed) =>
            receiver.verify(HttpServerRequest.fromClientRequest(signed)).pipe(
                Effect.map(Struct.get('id')),
                Effect.catchTag('HttpSecurityError', ({ reason }) => Effect.succeed(reason._tag)),
            ),
        );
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
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [primarySecret] })]);
        const request = yield* sender.buildRequest(url, { id: 'signed-id', event: { id: 'payload-id' } });
        const delivery = yield* receiver.verify(HttpServerRequest.fromClientRequest(request));
        assert.strictEqual(delivery.id, expected);
    }, Effect.provide(layer)),
);

it.effect(
    'returns an RFC 9457 Unauthorized problem for an unsigned Tailscale delivery without dispatch',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: Tailscale, secrets: [tailscaleSecret] });
        const client = webHandlerClient(receiver.receive(() => Effect.die('unsigned requests must not dispatch')));
        const response = yield* postJson(tailscaleBody).pipe(HttpClient.execute, Effect.provide(client));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'content-type'), yield* response.json], [401, Option.some(ProblemDetails.contentType), { type: ProblemDetails.blankType, status: 401, title: 'Unauthorized' }]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'malformed JSON', bytes: encoder.encode('not JSON'), limit: '1 MiB', status: 400 },
    { label: 'body over limit', bytes: tailscaleBody, limit: '64 B', status: 413 },
] as const)(
    'rejects Tailscale $label with $status before invoking the handler',
    Effect.fnUntraced(function* ({ bytes, limit, status }) {
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Tailscale, secrets: [tailscaleSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Tailscale.with({ maxBodySize: limit }), secrets: [tailscaleSecret] })]);
        const client = webHandlerClient(receiver.receive(() => Effect.die('refused request reached the handler')));
        const outgoing = yield* sender.sign(postJson(bytes), 'derived');
        const response = yield* outgoing.pipe(HttpClient.execute, Effect.provide(client));
        assert.strictEqual(response.status, status);
    }, Effect.provide(layer)),
);

it.effect.each([
    { requireContentType: true, status: 415, dispatched: [], mediaType: 'application/problem+json', content: { type: 'about:blank', status: 415, title: 'Unsupported Media Type' } },
    { requireContentType: false, status: 202, dispatched: ['example.com'], mediaType: 'application/json', content: { accepted: true } },
])(
    'answers a signed text/plain delivery with $status when requireContentType=$requireContentType',
    Effect.fnUntraced(function* ({ requireContentType, status, dispatched, mediaType, content }) {
        const seen = yield* Ref.make(Array.empty<string>());
        const receiver = yield* Receiver.make({ endpoint: Tailscale, secrets: [tailscaleSecret], requireContentType });
        const receive = receiver.receive(({ event }) => Ref.update(seen, Array.appendAll(event.map(({ tailnet }) => tailnet))).pipe(Effect.as(HttpServerResponse.jsonUnsafe({ accepted: true }, { status: 202 }))));
        const response = yield* HttpClient.execute(yield* plainText).pipe(Effect.provide(webHandlerClient(receive)));
        assert.deepStrictEqual([response.status, response.headers['content-type'], yield* Ref.get(seen)], [status, mediaType, dispatched]);
        assert.deepInclude(yield* response.json, content);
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
        const client = webHandlerClient(receiver.receive(() => Effect.die('preflight must not dispatch')));
        const request = HttpClientRequest.options(url, { headers: { 'webhook-request-origin': origin, 'webhook-request-callback': requested } });
        assert.strictEqual((yield* request.pipe(HttpClient.execute, Effect.provide(client))).status, status);
    }, Effect.provide(layer)),
);

it.effect.each([
    { required: true, originHeader: {}, status: 403 },
    { required: false, originHeader: {}, status: 204 },
    { required: false, originHeader: { 'webhook-request-origin': 'unlisted.example' }, status: 403 },
    { required: true, originHeader: { 'webhook-request-origin': origin }, status: 204 },
    { required: true, originHeader: { 'webhook-request-origin': `${origin.toUpperCase()}.` }, status: 204 },
])(
    'applies required=$required origin policy to $originHeader',
    Effect.fnUntraced(function* ({ required, originHeader, status }) {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin], requireOriginHeader: required } });
        const client = webHandlerClient(receiver.receive(() => Effect.void));
        const request = HttpClientRequest.post(url, { headers: { authorization: `Bearer ${Redacted.value(token)}`, ...originHeader }, body: HttpBody.uint8Array(cloudEventPayload, CloudEvents.contentType) });
        assert.strictEqual((yield* request.pipe(HttpClient.execute, Effect.provide(client))).status, status);
    }, Effect.provide(layer)),
);

it.effect(
    'answers wildcard abuse protection preflight with wildcard origin and rate',
    Effect.fnUntraced(function* () {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: '*', allowedRate: '*' } });
        const client = webHandlerClient(receiver.receive(() => Effect.die('preflight must not dispatch')));
        const response = yield* HttpClientRequest.options(url, { headers: { 'webhook-request-origin': 'any.example', 'webhook-request-rate': '100' } }).pipe(HttpClient.execute, Effect.provide(client));
        assert.strictEqual(response.status, 200);
        assertSome(Headers.get(response.headers, 'webhook-allowed-origin'), '*');
        assertSome(Headers.get(response.headers, 'webhook-allowed-rate'), '*');
        assertSome(Headers.get(response.headers, 'allow'), 'POST, OPTIONS');
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'with abuseProtection', abuseProtection: { allowedOrigins: [origin] } as const, allow: 'POST, OPTIONS' },
    { label: 'without abuseProtection', abuseProtection: undefined, allow: 'POST' },
])(
    'answers GET $label with 405 and Allow: $allow',
    Effect.fnUntraced(function* ({ abuseProtection, allow }) {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], ...(abuseProtection !== undefined && { abuseProtection }) });
        const response = yield* HttpClientRequest.get(url).pipe(HttpClient.execute, Effect.provide(webHandlerClient(receiver.receive(() => Effect.die('unsupported method must not dispatch')))));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'allow')], [405, Option.some(allow)]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { status: 204, cacheControl: Option.some('private') },
    { status: 400, cacheControl: Option.none() },
])(
    'answers $status to a query-authenticated delivery with Cache-Control $cacheControl',
    Effect.fnUntraced(function* ({ status, cacheControl }) {
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token] });
        const request = HttpClientRequest.post(url, { urlParams: { access_token: Redacted.value(token) }, body: HttpBody.uint8Array(cloudEventPayload, CloudEvents.contentType) });
        const response = yield* HttpClient.execute(request).pipe(Effect.provide(webHandlerClient(receiver.receive(() => Effect.succeed(HttpServerResponse.empty({ status }))))));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'cache-control')], [status, cacheControl]);
    }, Effect.provide(layer)),
);

it.effect(
    'verifies each mounted delivery with the secrets its headers select',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Json });
        const senders = yield* Effect.all({ first: Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }), second: Sender.make({ endpoint, secrets: [secondarySecret], egress: Egress.permissive }) });
        const seen = yield* Ref.make(Array.empty<string>());
        const path = '/events';
        const prefix = '/webhooks';
        const mounted = new URL(HttpRouter.prefixPath(path, prefix), url);
        const routes = Receiver.layerRouter(
            [
                Receiver.mount(endpoint, {
                    path,
                    resolveSecrets: (headers) =>
                        Headers.get(headers, 'x-tenant').pipe(
                            Option.flatMap((tenant) => Record.get(tenantSecrets, tenant)),
                            Effect.fromOption,
                        ),
                    handle: ({ id }) => Ref.update(seen, Array.append(id)),
                }),
            ],
            { prefix },
        );
        const requestContext = Context.make(Clock.Clock, yield* Clock.Clock);
        const served = yield* Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(routes.pipe(Layer.provideMerge(layer)), { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        );
        const statuses = yield* Effect.forEach(
            [
                { sender: senders.first, tenant: 't1', id: 'msg_1' },
                { sender: senders.second, tenant: 't2', id: 'msg_2' },
                { sender: senders.first, tenant: 't2', id: 'msg_3' },
            ],
            ({ sender, tenant, id }) =>
                sender.buildRequest(mounted, { id, event: null }).pipe(
                    Effect.map(HttpClientRequest.setHeader('x-tenant', tenant)),
                    Effect.flatMap(HttpClientRequest.toWeb),
                    Effect.flatMap((request) => Effect.promise(() => served.handler(request, requestContext))),
                    Effect.map(({ status }) => status),
                ),
        );
        assert.deepStrictEqual(statuses, [204, 204, 401]);
        assert.deepStrictEqual(yield* Ref.get(seen), ['msg_1', 'msg_2']);
    }, Effect.provide(layer)),
);

it.effect(
    'counts each received and sent message, failed sends under their error type',
    Effect.fnUntraced(
        function* () {
            const endpoint = Endpoint.make({ protocol: Scheme.standard, payload: Schema.Int });
            const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint, secrets: [primarySecret], egress: Egress.permissive }), Receiver.make({ endpoint, secrets: [primarySecret] })]);
            const client = webHandlerClient(receiver.receive(({ event }) => Effect.succeed(HttpServerResponse.empty({ status: event }))));
            yield* Effect.forEach([204, 204, 500], (status) => sender.deliver(url, { event: status }).pipe(Effect.result), { discard: true }).pipe(Effect.provide(client));
            const counts = yield* Effect.all({
                received: Receiver.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'receive' }), Metric.value),
                sent: Sender.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send' }), Metric.value),
                failed: Sender.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': 'send', 'error.type': 'HttpClientError' }), Metric.value),
            });
            assert.deepStrictEqual(
                Record.map(counts, ({ count }) => count),
                { received: 3, sent: 2, failed: 1 },
            );
        },
        Effect.provide(layer),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
