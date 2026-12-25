import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { EgressPolicy } from '@rasm/http/policy/egress';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { GitHub } from '@rasm/webhooks/providers/github';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Pulumi } from '@rasm/webhooks/providers/pulumi';
import { Shopify } from '@rasm/webhooks/providers/shopify';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Twilio } from '@rasm/webhooks/providers/twilio';
import { HeaderScheme } from '@rasm/webhooks/signing/header-scheme';
import { Array, Effect, Function, Layer, Metric, Option, Record, Redacted, Ref, Schema, Struct } from 'effect';
import { FetchHttpClient, Headers, HttpClient, HttpClientRequest, HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [FIXTURES] ------------------------------------------------------------------------

const first = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
const second = Redacted.make('whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD');
const stranger = Redacted.make('whsec_plJ3nmyCDGBKInavdOK15jsl');
const jsonBody = '{"test": 2432232314}';
const bodySha256 = 'ae858931f67887e8150d6f96c9fe03062c1df36b4464c4ddc8e002c084d5d198';
const signedAtMillis = 1_614_265_330_000;
const post = (url: string | URL = 'https://hooks.test/in', body = jsonBody, contentType = 'application/json') => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyText(body, contentType));
const services = Layer.merge(layer, FetchHttpClient.layer);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SIGNATURES]

it.effect.each([HeaderScheme.standard, Tailscale.scheme])(
    'accepts a delivery five minutes from its clock either way and refuses one second more',
    Effect.fnUntraced(function* (scheme) {
        const [{ sign }, receiver] = yield* Effect.all([scheme.loadSigner([first]), Endpoint.make({ scheme, payload: Schema.Json }).receiver({ secrets: [first] })]);
        yield* TestClock.setTime(signedAtMillis);
        const signedRequest = HttpServerRequest.fromClientRequest(yield* sign(post(), { nonce: 'msg_edge' }));
        const results = yield* Effect.forEach([-301, -300, 300, 301], (seconds) => Effect.andThen(TestClock.setTime(signedAtMillis + seconds * 1000), outcome(receiver.verify(signedRequest))));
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
        const results = yield* Effect.forEach([HeaderScheme.standard, Stripe.scheme], (scheme) =>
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
    { label: 'the id its signature covers, over that of the payload', endpoint: Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.JsonObject, deliveryId: Function.constant('payload-id') }), header: 'webhook-id', ids: ['msg_key', 'msg_key', 'Mismatch'] },
    { label: 'the digest of its body, where no signature covers an id and the payload states an empty one', endpoint: Endpoint.make({ ...GitHub, deliveryId: Function.constant('') }), header: 'x-github-delivery', ids: [bodySha256, bodySha256, bodySha256] },
    { label: 'the digest of its body', endpoint: Endpoint.make({ scheme: Tailscale.scheme, payload: Schema.Json }), header: 'tailscale-id', ids: [bodySha256, bodySha256, bodySha256] },
])(
    'keys a delivery and its retry by $label',
    Effect.fnUntraced(function* ({ endpoint, header, ids }) {
        const [{ sign }, receiver] = yield* Effect.all([endpoint.scheme.loadSigner([first]), endpoint.receiver({ secrets: [first] })]);
        const signedRequest = yield* sign(post(), { nonce: 'msg_key' });
        const retryRequest = yield* Effect.andThen(TestClock.adjust('1 minute'), sign(post(), { nonce: 'msg_key' }));
        const keys = yield* Effect.forEach([signedRequest, retryRequest, HttpClientRequest.setHeader(signedRequest, header, 'replayed')], (request) =>
            receiver.verify(HttpServerRequest.fromClientRequest(request)).pipe(Effect.matchEffect({ onSuccess: ({ id }) => Effect.succeed(id), onFailure: (error) => outcome(Effect.fail(error)) })),
        );
        assert.deepStrictEqual(keys, ids);
    }, Effect.provide(services)),
);

it.effect.each([
    { provider: 'GitHub', header: 'x-github-delivery', endpoint: Endpoint.make({ ...GitHub, deliveryId: Function.constant('') }) },
    { provider: 'Pulumi', header: 'pulumi-webhook-id', endpoint: Pulumi },
    { provider: 'Shopify', header: 'x-shopify-webhook-id', endpoint: Shopify },
])(
    'keys a $provider delivery sent again under another $header by the same id, and hands on the one sent',
    Effect.fnUntraced(function* ({ header, endpoint }) {
        const [{ sign }, receiver] = yield* Effect.all([endpoint.scheme.loadSigner([first]), endpoint.receiver({ secrets: [first] })]);
        const signedRequest = yield* sign(post(), { nonce: 'sent' });
        const deliveries = yield* Effect.forEach(['sent', 'replayed', ''], (id) => receiver.verify(HttpServerRequest.fromClientRequest(HttpClientRequest.setHeader(signedRequest, header, id))));
        assert.deepStrictEqual<unknown>(
            deliveries.map(({ id, providerId }) => [id, Option.getOrUndefined(providerId)]),
            [
                [bodySha256, 'sent'],
                [bodySha256, 'replayed'],
                [bodySha256, undefined],
            ],
        );
    }, Effect.provide(services)),
);

it.effect(
    'keys a Twilio delivery by the address and fields its signature covers, in whatever order and under whatever token they are sent again',
    Effect.fnUntraced(function* () {
        const [{ sign }, receiver] = yield* Effect.all([Twilio.scheme.loadSigner([first]), Twilio.receiver({ secrets: [first] })]);
        const read = Effect.fnUntraced(function* (signature: Headers.Headers, path: string, form: string, token: string) {
            const request = post(new URL(path, 'https://hooks.test'), form, Twilio.contentType).pipe(HttpClientRequest.setHeaders(signature), HttpClientRequest.setHeader('i-twilio-idempotency-token', token));
            const { id, providerId } = yield* receiver.verify(HttpServerRequest.fromClientRequest(request));
            return { id, token: Option.getOrUndefined(providerId) };
        });
        const signatureFor = Effect.fnUntraced(function* (path: string, form: string) {
            const { headers } = yield* sign(post(new URL(path, 'https://hooks.test'), form, Twilio.contentType), { nonce: '' });
            return Headers.fromInput(Struct.pick(headers, ['x-twilio-signature']));
        });
        const [gatherSignature, menuSignature] = yield* Effect.all([signatureFor('/gather', 'CallSid=CA1&Digits=1'), signatureFor('/menu', 'CallSid=CA1&Digits=1')]);
        const [original, replay, menuDelivery] = yield* Effect.all([read(gatherSignature, '/gather', 'CallSid=CA1&Digits=1', 't1'), read(gatherSignature, '/gather', 'Digits=1&CallSid=CA1&Digits=1', 't2'), read(menuSignature, '/menu', 'CallSid=CA1&Digits=1', 't3')]);
        assert.deepStrictEqual([original.token, replay.token, menuDelivery.token], ['t1', 't2', 't3']);
        assert.deepStrictEqual([original.id, replay.id === original.id, menuDelivery.id === original.id], [hash('sha256', 'https://hooks.test/gatherCallSidCA1Digits1'), true, false]);
    }, Effect.provide(services)),
);

// --- [ANSWERS]

it.effect(
    'says why it refuses another media type',
    Effect.fnUntraced(function* () {
        const base = yield* serve(Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.Json }).layerReceiver({ path: '/in', secrets: [first], handle: () => Effect.die('refused delivery reached its handler') }));
        const response = yield* HttpClient.execute(post(new URL('/in', base), jsonBody, 'text/plain'));
        const { detail, ...problem } = yield* Schema.decodeUnknownEffect(Schema.StructWithRest(Schema.Struct({ detail: Schema.NonEmptyString }), [Schema.JsonObject]))(yield* response.json);
        assert.deepStrictEqual<unknown>([response.headers['content-type'], problem, detail.includes('text/plain')], ['application/problem+json', { type: 'about:blank', status: 415, title: 'Unsupported Media Type' }, true]);
    }, Effect.provide(services)),
);

it.effect.each([
    { label: 'no signature', body: jsonBody, contentType: 'application/json', isSigned: false, status: 401 },
    { label: 'a body that is no JSON', body: 'not JSON', contentType: 'application/json', isSigned: true, status: 400 },
    { label: 'a body over its limit', body: `"${'a'.repeat(64)}"`, contentType: 'application/json', isSigned: true, status: 413 },
    { label: 'another media type', body: jsonBody, contentType: 'text/plain', isSigned: true, status: 415 },
])(
    'answers a delivery with $label by $status before its handler runs',
    Effect.fnUntraced(function* ({ body, contentType, isSigned, status }) {
        const endpoint = Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.Json, maxBodySize: '64 B' });
        const base = yield* serve(endpoint.layerReceiver({ path: '/in', secrets: [first], handle: () => Effect.die('refused delivery reached its handler') }));
        const { sign } = yield* HeaderScheme.standard.loadSigner([first]);
        const request = post(new URL('/in', base), body, contentType);
        const response = yield* HttpClient.execute(isSigned ? yield* sign(request, { nonce: 'msg_refused' }) : request);
        assert.strictEqual(response.status, status);
    }, Effect.provide(services)),
);

it.effect(
    'answers with the response of its handler, else with 204, and takes any media type when told to',
    Effect.fnUntraced(function* () {
        const endpoint = Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.Literals(['created', 'deleted']) });
        const base = yield* serve(endpoint.layerReceiver({ path: '/in', secrets: [first], requireContentType: false, handle: ({ event }) => Effect.succeed(event === 'created' ? HttpServerResponse.jsonUnsafe({ accepted: true }, { status: 202 }) : undefined) }));
        const { sign } = yield* HeaderScheme.standard.loadSigner([first]);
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
        const response = yield* HttpClient.execute(post(new URL('/in?access_token=token', base), '{"specversion":"1.0","id":"ce-1","source":"/orders","type":"com.example.order"}', 'application/cloudevents+json'));
        assert.deepStrictEqual([response.status, response.headers['cache-control']], [status, cacheControl]);
    }, Effect.provide(services)),
);

it.effect(
    'verifies each delivery with the secrets its own request selects',
    Effect.fnUntraced(function* () {
        const deliveryIds = yield* Ref.make<readonly string[]>([]);
        const endpoint = Endpoint.make({ scheme: HeaderScheme.standard, payload: Schema.Json });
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
                handle: ({ id }) => Ref.update(deliveryIds, Array.append(id)),
            }),
        );
        const statuses = yield* Effect.forEach([['t1', first] as const, ['t2', second] as const, ['t2', first] as const, ['t3', first] as const], ([tenant, secret]) =>
            Effect.gen(function* () {
                const { sign } = yield* HeaderScheme.standard.loadSigner([secret]);
                return (yield* HttpClient.execute(yield* sign(post(new URL(`/tenants/${tenant}`, base)), { nonce: tenant }))).status;
            }),
        );
        assert.deepStrictEqual(
            [statuses, yield* Ref.get(deliveryIds)],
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
            const series = (yield* Metric.snapshot).flatMap(({ id, attributes, state }) => ('count' in state && id.startsWith('messaging.') ? [[id, attributes?.['messaging.operation.name'], attributes?.['error.type'], state.count, 'sum' in state ? state.sum : undefined]] : []));
            assert.includeDeepMembers(series, [
                ['messaging.process.duration', 'process', undefined, 3, 3],
                ['messaging.client.consumed.messages', 'process', undefined, 3, undefined],
                ['messaging.client.sent.messages', 'send', undefined, 2, undefined],
                ['messaging.client.sent.messages', 'send', 'StatusCodeError', 1, undefined],
            ]);
        },
        Effect.provide(services),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
