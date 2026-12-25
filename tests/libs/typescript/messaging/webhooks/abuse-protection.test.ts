import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { EgressPolicy } from '@rasm/http/policy/egress';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Effect, Layer, Option, Redacted } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpRouter, HttpServerResponse } from 'effect/http';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [FIXTURES] ------------------------------------------------------------------------

const origin = 'events.sender.example';
const secrets = [Redacted.make('token')] as const;
const services = Layer.merge(layer, FetchHttpClient.layer);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [RECEIVING]

it.effect.each([
    { required: true, headers: {}, status: 403 },
    { required: false, headers: {}, status: 204 },
    { required: false, headers: { 'webhook-request-origin': 'unlisted.example' }, status: 403 },
    { required: true, headers: { 'webhook-request-origin': `${origin.toUpperCase()}.` }, status: 204 },
])(
    'answers a delivery from $headers with $status when an origin is required=$required',
    Effect.fnUntraced(function* ({ required, headers, status }) {
        const base = yield* serve(CloudEvents.layerReceiver({ path: '/in', secrets, abuseProtection: { allowedOrigins: [origin], requireOriginHeader: required }, handle: () => Effect.void }));
        const response = yield* HttpClientRequest.post(new URL('/in', base), { headers: { authorization: 'Bearer token', ...headers } }).pipe(HttpClientRequest.bodyText('{"specversion":"1.0","id":"ce-1","source":"/orders","type":"com.example.order"}', 'Application/CloudEvents+JSON; charset=utf-8'), HttpClient.execute);
        assert.strictEqual(response.status, status);
    }, Effect.provide(services)),
);

it.effect.each([
    { allowedOrigins: [origin], headers: { 'webhook-request-origin': origin, 'webhook-request-callback': 'https://callbacks.example/confirm' }, status: 200, rate: '*' },
    { allowedOrigins: [origin], headers: { 'webhook-request-origin': origin, 'webhook-request-rate': 'fast' }, status: 200, rate: '*' },
    { allowedOrigins: [origin], headers: { 'webhook-request-origin': origin, 'webhook-request-callback': 'https://unlisted.example/confirm' }, status: 403, rate: undefined },
    { allowedOrigins: [origin], headers: { 'webhook-request-origin': 'unlisted.example' }, status: 403, rate: undefined },
    { allowedOrigins: '*', headers: { 'webhook-request-origin': '.' }, status: 403, rate: undefined },
    { allowedOrigins: [origin], headers: {}, status: 403, rate: undefined },
] as const)(
    'answers a validation request with $headers by $status',
    Effect.fnUntraced(function* ({ allowedOrigins, headers, status, rate }) {
        const base = yield* serve(CloudEvents.layerReceiver({ path: '/in', secrets, abuseProtection: { allowedOrigins, callbacks: EgressPolicy.make({ hosts: ['callbacks.example'] }) }, handle: () => Effect.die('validation request reached the handler') }));
        const response = yield* HttpClient.options(new URL('/in', base), { headers });
        assert.deepStrictEqual([response.status, response.headers['webhook-allowed-rate']], [status, rate]);
    }, Effect.provide(services)),
);

it.effect.each([
    { abuseProtection: undefined, allow: 'POST' },
    { abuseProtection: { allowedOrigins: '*' } as const, allow: 'POST, OPTIONS' },
])(
    'refuses GET and names the methods it takes, $allow',
    Effect.fnUntraced(function* ({ abuseProtection, allow }) {
        const base = yield* serve(CloudEvents.layerReceiver({ path: '/in', secrets, abuseProtection, handle: () => Effect.die('GET reached the handler') }));
        const response = yield* HttpClient.get(new URL('/in', base));
        assert.deepStrictEqual([response.status, response.headers['allow']], [405, allow]);
    }, Effect.provide(services)),
);

// --- [SENDING]

it.effect.each([
    { requestedRate: 60, protection: { allowedOrigins: [origin], allowedRate: 120 } as const, agreement: { allowedOrigin: origin, allowedRate: Option.some(60) } },
    { requestedRate: 200, protection: { allowedOrigins: [origin], allowedRate: 120 } as const, agreement: { allowedOrigin: origin, allowedRate: Option.some(120) } },
    { requestedRate: 60, protection: { allowedOrigins: '*', allowedRate: '*' } as const, agreement: { allowedOrigin: '*', allowedRate: Option.none() } },
])(
    'agrees on $agreement for a sender asking for $requestedRate requests per minute',
    Effect.fnUntraced(function* ({ requestedRate, protection, agreement }) {
        const base = yield* serve(CloudEvents.layerReceiver({ path: '/in', secrets, abuseProtection: { ...protection, callbacks: EgressPolicy.make({ hosts: ['callbacks.example'] }) }, handle: () => Effect.die('validation request reached the handler') }));
        const sender = yield* CloudEvents.sender({ secrets, egress: EgressPolicy.permissive, origin });
        const ask = (callback: string) => sender.requestValidation({ url: new URL('/in', base) }, { rate: requestedRate, callback: new URL('/confirm', callback) });
        assert.deepStrictEqual(yield* ask('https://callbacks.example'), { ...agreement, allow: Option.some(['POST', 'OPTIONS'] as const) });
        assert.strictEqual(yield* outcome(ask('https://unlisted.example')), 'StatusCodeError');
    }, Effect.provide(services)),
);

it.effect.each([
    { headers: { allow: 'GET', 'webhook-allowed-origin': origin, 'webhook-allowed-rate': '60' }, refusal: 'DisallowedMethod' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': 'unlisted.example', 'webhook-allowed-rate': '60' }, refusal: 'DisallowedOrigin' },
    { headers: { allow: 'POST' }, refusal: 'DisallowedOrigin' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': origin }, refusal: 'DisallowedRate' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': origin, 'webhook-allowed-rate': '0' }, refusal: 'DisallowedRate' },
])(
    'takes the answer $headers for no consent, $refusal',
    Effect.fnUntraced(function* ({ headers, refusal }) {
        const base = yield* serve(HttpRouter.add('OPTIONS', '/in', HttpServerResponse.empty({ status: 200, headers })));
        const sender = yield* CloudEvents.sender({ secrets, egress: EgressPolicy.permissive, origin });
        assert.strictEqual(yield* outcome(sender.requestValidation({ url: new URL('/in', base) }, { rate: 60 })), refusal);
    }, Effect.provide(services)),
);

it.effect(
    'asks for no agreement without an origin, or under one that is a URL',
    Effect.fnUntraced(function* () {
        const sender = yield* CloudEvents.sender({ secrets, egress: EgressPolicy.permissive });
        assert.strictEqual(yield* outcome(sender.requestValidation({ url: 'https://hooks.test/in' })), 'IllegalArgumentError');
        assert.strictEqual(yield* outcome(CloudEvents.sender({ secrets, origin: 'https://events.sender.example' })), 'IllegalArgumentError');
    }, Effect.provide(services)),
);
