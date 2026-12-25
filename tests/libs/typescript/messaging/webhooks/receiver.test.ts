import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { EgressPolicy } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Shopify } from '@rasm/webhooks/providers/shopify';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Effect, Function, Layer, Metric, Record, Redacted, Ref, Schema } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [FIXTURES] ------------------------------------------------------------------------

const first = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
const second = Redacted.make('whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD');
const stranger = Redacted.make('whsec_plJ3nmyCDGBKInavdOK15jsl');
const jsonBody = '{"test": 2432232314}';
const bodySha256 = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
const at = 1_614_265_330_000;
const post = (url: string | URL = 'https://hooks.test/in', body = jsonBody, contentType = 'application/json') => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyText(body, contentType));
const services = Layer.merge(layer, FetchHttpClient.layer);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SIGNATURES]

it.effect.each([Scheme.standard, Tailscale.scheme])(
    'accepts a delivery five minutes from its clock either way and refuses one second more',
    Effect.fnUntraced(function* (scheme) {
        const [{ sign }, receiver] = yield* Effect.all([scheme.loadSigner([first]), Endpoint.make({ scheme, payload: Schema.Json }).receiver({ secrets: [first] })]);
        yield* TestClock.setTime(at);
        const signed = HttpServerRequest.fromClientRequest(yield* sign(post(), { nonce: 'msg_edge' }));
        const results = yield* Effect.forEach([-301, -300, 300, 301], (seconds) => Effect.andThen(TestClock.setTime(at + seconds * 1000), outcome(receiver.verify(signed))));
        assert.deepStrictEqual(results, ['Stale', 'accepted', 'accepted', 'Stale']);
    }, Effect.provide(services)),
);

it.effect.each([
    { signedBy: [first, second], heldBy: [first], expected: 'accepted' },
    { signedBy: [first, second], heldBy: [second], expected: 'accepted' },
    { signedBy: [first, second], heldBy: [stranger, second], expected: 'accepted' },
    { signedBy: [first], heldBy: [second, first], expected: 'accepted' },
    { signedBy: [first, second], heldBy: [stranger], expected: 'Mismatch' },
    { signedBy: [first], heldBy: [second], expected: 'Mismatch' },
] satisfies readonly { readonly signedBy: Array.NonEmptyArray<typeof first>; readonly heldBy: Array.NonEmptyArray<typeof first>; readonly expected: string }[])(
    'answers $expected while the secrets of a sender and a receiver rotate',
    Effect.fnUntraced(function* ({ signedBy, heldBy, expected }) {
        const results = yield* Effect.forEach([Scheme.standard, Stripe.scheme], (scheme) =>
            Effect.gen(function* () {
                const [{ sign }, receiver] = yield* Effect.all([scheme.loadSigner(signedBy), Endpoint.make({ scheme, payload: Schema.Json }).receiver({ secrets: heldBy })]);
                return yield* outcome(receiver.verify(HttpServerRequest.fromClientRequest(yield* sign(post(), { nonce: 'msg_rot' }))));
            }),
        );
        assert.deepStrictEqual(results, [expected, expected]);
    }, Effect.provide(services)),
);

// --- [IDENTITY]

it.effect.each([
    { label: 'the id its signature covers, over that of the payload', endpoint: Endpoint.make({ scheme: Scheme.standard, payload: Schema.JsonObject, deliveryId: Function.constant('payload-id') }), header: 'webhook-id', ids: ['msg_key', 'msg_key', 'Mismatch'] },
    { label: 'the id its provider names', endpoint: Endpoint.make({ ...Shopify, payload: Schema.JsonObject }), header: 'x-shopify-webhook-id', ids: ['msg_key', 'msg_key', 'replayed'] },
    { label: 'the digest of its body', endpoint: Endpoint.make({ scheme: Tailscale.scheme, payload: Schema.Json }), header: 'tailscale-id', ids: [bodySha256, bodySha256, bodySha256] },
])(
    'keys a delivery and its retry by $label',
    Effect.fnUntraced(function* ({ endpoint, header, ids }) {
        const [{ sign }, receiver] = yield* Effect.all([endpoint.scheme.loadSigner([first]), endpoint.receiver({ secrets: [first] })]);
        const signed = yield* sign(post(), { nonce: 'msg_key' });
        const retried = yield* Effect.andThen(TestClock.adjust('1 minute'), sign(post(), { nonce: 'msg_key' }));
        const keys = yield* Effect.forEach([signed, retried, HttpClientRequest.setHeader(signed, header, 'replayed')], (request) => receiver.verify(HttpServerRequest.fromClientRequest(request)).pipe(Effect.matchEffect({ onSuccess: ({ id }) => Effect.succeed(id), onFailure: (error) => outcome(Effect.fail(error)) })));
        assert.deepStrictEqual(keys, ids);
    }, Effect.provide(services)),
);

// --- [ANSWERS]

it.effect.each([
    { label: 'no signature', body: jsonBody, contentType: 'application/json', signed: false, status: 401 },
    { label: 'a body that is no JSON', body: 'not JSON', contentType: 'application/json', signed: true, status: 400 },
    { label: 'a body over its limit', body: `"${'a'.repeat(64)}"`, contentType: 'application/json', signed: true, status: 413 },
    { label: 'another media type', body: jsonBody, contentType: 'text/plain', signed: true, status: 415 },
])(
    'answers a delivery with $label by $status before its handler runs',
    Effect.fnUntraced(function* ({ body, contentType, signed, status }) {
        const endpoint = Endpoint.make({ scheme: Scheme.standard, payload: Schema.Json, maxBodySize: '64 B' });
        const base = yield* serve(endpoint.layerReceiver({ path: '/in', secrets: [first], handle: () => Effect.die('refused delivery reached its handler') }));
        const { sign } = yield* Scheme.standard.loadSigner([first]);
        const request = post(new URL('/in', base), body, contentType);
        const response = yield* HttpClient.execute(signed ? yield* sign(request, { nonce: 'msg_refused' }) : request);
        assert.strictEqual(response.status, status);
    }, Effect.provide(services)),
);

it.effect(
    'answers with the response of its handler, else with 204, and takes any media type when told to',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ scheme: Scheme.standard, payload: Schema.Literals(['created', 'deleted']) });
        const base = yield* serve(endpoint.layerReceiver({ path: '/in', secrets: [first], requireContentType: false, handle: ({ event }) => Effect.succeed(event === 'created' ? HttpServerResponse.jsonUnsafe({ accepted: true }, { status: 202 }) : undefined) }));
        const { sign } = yield* Scheme.standard.loadSigner([first]);
        const statuses = yield* Effect.forEach(['"created"', '"deleted"'], (body) =>
            sign(post(new URL('/in', base), body, 'text/plain'), { nonce: 'msg_answer' }).pipe(
                Effect.flatMap(HttpClient.execute),
                Effect.map(({ status }) => status),
            ),
        );
        assert.deepStrictEqual(statuses, [202, 204]);
    }, Effect.provide(services)),
);

it.effect.each([
    { status: 204, cacheControl: 'private' },
    { status: 400, cacheControl: undefined },
])(
    'answers a token sent in the URL by $status with Cache-Control $cacheControl',
    Effect.fnUntraced(function* ({ status, cacheControl }) {
        const base = yield* serve(CloudEvents.layerReceiver({ path: '/in', secrets: [Redacted.make('token')], handle: () => Effect.succeed(HttpServerResponse.empty({ status })) }));
        const response = yield* HttpClient.execute(post(new URL('/in?access_token=token', base), '{"specversion":"1.0","id":"ce-1","source":"/orders","type":"com.example.order"}', CloudEvents.contentType));
        assert.deepStrictEqual([response.status, response.headers['cache-control']], [status, cacheControl]);
    }, Effect.provide(services)),
);

it.effect(
    'verifies each delivery with the secrets its own request selects',
    Effect.fnUntraced(function* () {
        const seen = yield* Ref.make<readonly string[]>([]);
        const endpoint = Endpoint.make({ scheme: Scheme.standard, payload: Schema.Json });
        const tenants = Record.fromEntries([
            ['t1', first],
            ['t2', second],
        ]);
        const base = yield* serve(
            endpoint.layerReceiver({
                path: '/tenants/:tenant',
                secrets: () =>
                    HttpRouter.params.pipe(
                        Effect.flatMap(({ tenant = '' }) => Effect.fromOption(Record.get(tenants, tenant))),
                        Effect.map((secret) => [secret] as const),
                    ),
                handle: ({ id }) => Ref.update(seen, Array.append(id)),
            }),
        );
        const statuses = yield* Effect.forEach([['t1', first] as const, ['t2', second] as const, ['t2', first] as const, ['t3', first] as const], ([tenant, secret]) =>
            Effect.gen(function* () {
                const { sign } = yield* Scheme.standard.loadSigner([secret]);
                return (yield* HttpClient.execute(yield* sign(post(new URL(`/tenants/${tenant}`, base)), { nonce: tenant }))).status;
            }),
        );
        assert.deepStrictEqual(
            [statuses, yield* Ref.get(seen)],
            [
                [204, 204, 401, 404],
                ['t1', 't2'],
            ],
        );
    }, Effect.provide(services)),
);

it.effect(
    'counts each message sent and each handled, with the time its handler took, a failed one under its error type',
    Effect.fnUntraced(
        function* () {
            const endpoint = Endpoint.make({ scheme: Paddle.scheme, payload: Schema.Int });
            const base = yield* serve(endpoint.layerReceiver({ path: '/in', secrets: [first], handle: ({ event }) => Effect.as(TestClock.adjust('1 second'), HttpServerResponse.empty({ status: event })) }));
            const sender = yield* endpoint.sender({ secrets: [first], egress: EgressPolicy.permissive });
            yield* Effect.forEach([204, 204, 500], (event) => Effect.result(sender.deliver({ url: new URL('/in', base) }, { event })), { discard: true });
            const named = (name: string, attributes = {}) => Metric.withAttributes({ 'messaging.system.name': 'webhook', 'messaging.operation.name': name, ...attributes });
            const { count: handled, sum } = yield* Receiver.metrics.duration.pipe(named('process'), Metric.value);
            const counts = yield* Effect.all([Receiver.metrics.count.pipe(named('process'), Metric.value), Sender.metrics.count.pipe(named('send'), Metric.value), Sender.metrics.count.pipe(named('send', { 'error.type': 'StatusCodeError' }), Metric.value)]);
            assert.deepStrictEqual([counts.map(({ count }) => count), handled, sum], [[3, 2, 1], 3, 3]);
        },
        Effect.provide(services),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
