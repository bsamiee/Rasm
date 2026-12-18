import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Array, Effect, Option, Redacted, Ref, Schema } from 'effect';
import { Headers, HttpClient, HttpClientRequest, HttpServerResponse } from 'effect/http';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport, send } = DeliveryFixture;
const origin = 'events.sender.example';
const token = Redacted.make('ce-bearer-token');
const payload = Fixture.encoder.encode('{"specversion":"1.0","id":"ce-1","source":"https://events.sender.example/orders","type":"com.example.order.created","data":{"total":42}}');

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { rate: 60, granted: Option.some(60) },
    { rate: 200, granted: Option.some(120) },
])(
    'grants a requested rate of $rate only up to the configured ceiling',
    Effect.fnUntraced(function* ({ rate, granted }) {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive, origin });
        const receiver = yield* Receiver.make({ endpoint: CloudEvents, secrets: [token], abuseProtection: { allowedOrigins: [origin], allowedRate: 120 } });
        const answer = yield* sender.preflight(url, { rate }).pipe(Effect.provide(transport(receiver.receive(() => Effect.die('preflight must not dispatch')))));
        assert.deepStrictEqual(answer, { allowedOrigin: origin, allowedRate: granted, allow: Option.some(['POST', 'OPTIONS'] as const) });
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
    { headers: { allow: 'GET', 'webhook-allowed-origin': origin, 'webhook-allowed-rate': '60' }, reason: 'DisallowedMethod' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': 'unlisted.example', 'webhook-allowed-rate': '60' }, reason: 'DisallowedOrigin' },
    { headers: { allow: 'POST', 'webhook-allowed-origin': origin }, reason: 'DisallowedRate' },
])(
    'refuses an unsuccessful preflight agreement with $reason',
    Effect.fnUntraced(function* ({ headers, reason }) {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive, origin });
        const client = transport(Effect.succeed(HttpServerResponse.empty({ status: 200, headers })));
        const error = yield* sender.preflight(url, { rate: 60 }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(error._tag === 'WebhookError' ? [error._tag, error.reason._tag] : [error._tag], ['WebhookError', reason]);
    }, Effect.provide(layer)),
);

it.effect(
    'requires an origin before sending a preflight request',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [token], egress: Egress.permissive });
        const error = yield* sender.preflight(url).pipe(Effect.provide(transport(Effect.die('preflight missing origin must not reach transport'))), Effect.flip);
        assert.strictEqual(error._tag, 'IllegalArgumentError');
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
        const request = HttpClientRequest.post(url, { headers: { authorization: `Bearer ${Redacted.value(token)}`, ...originHeader } }).pipe(HttpClientRequest.bodyUint8Array(payload, 'application/cloudevents+json'));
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
        const request = HttpClientRequest.post(`${url}?access_token=${Redacted.value(token)}`, { headers: { 'webhook-request-origin': origin } }).pipe(HttpClientRequest.bodyUint8Array(payload, 'application/cloudevents+json'));
        const seen = yield* Ref.make(Array.empty<readonly [string, string]>());
        const response = yield* request.pipe(HttpClient.execute, Effect.provide(transport(receiver.receive(({ id, event }) => Ref.update(seen, Array.append([id, event.type] as const))))));
        assert.deepStrictEqual([response.status, Headers.get(response.headers, 'cache-control'), yield* Ref.get(seen)], [204, Option.some('private'), [['ce-1', 'com.example.order.created']]]);
    }, Effect.provide(layer)),
);

it.effect(
    'completes the WEV-v1 HTTP challenge without dispatching a delivery',
    Effect.fnUntraced(function* () {
        const { sender, receiver } = yield* Fixture.makePair(Scheme.standard, Fixture.vectors.standard.secret);
        const client = transport(receiver.receive(() => Effect.die('challenge must not reach delivery handler')));
        yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client));
    }, Effect.provide(layer)),
);

it.effect(
    'completes the WEV-v2a HTTP challenge with a verify-only public key',
    Effect.fnUntraced(function* () {
        const scheme = Scheme.standardAsymmetric('endpoint-123');
        const [sender, receiver] = yield* Effect.all([Fixture.makeSender(scheme, Fixture.vectors.ed25519.secret), Fixture.makeReceiver(scheme, Fixture.vectors.ed25519.public)]);
        const client = transport(receiver.receive(() => Effect.die('challenge must not reach delivery handler')));
        yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client));
    }, Effect.provide(layer)),
);

it.effect(
    'rejects an invalid endpoint challenge response',
    Effect.fnUntraced(function* () {
        const sender = yield* Fixture.makeSender(Scheme.standard, Fixture.vectors.standard.secret);
        const client = transport(Effect.succeed(HttpServerResponse.empty({ status: 204, headers: { 'webhook-challenge-response': 'v1,invalid' } })));
        const error = yield* sender.verifyEndpoint(url, { challenge: 'wev-challenge-123' }).pipe(Effect.provide(client), Effect.flip);
        assert.deepStrictEqual(error._tag === 'HttpSecurityError' ? [error._tag, error.reason._tag] : [error._tag], ['HttpSecurityError', 'Mismatch']);
    }, Effect.provide(layer)),
);

it.effect(
    'rejects unsupported challenge schemes and empty challenges without a transport call',
    Effect.fnUntraced(function* () {
        const [github, standard] = yield* Effect.all([Fixture.makeSender(Scheme.github, 'gh-secret'), Fixture.makeSender(Scheme.standard, Fixture.vectors.standard.secret)]);
        const client = transport(Effect.die('invalid challenge must not reach transport'));
        const failures = yield* Effect.all([Effect.flip(github.verifyEndpoint(url)), Effect.flip(standard.verifyEndpoint(url, { challenge: '' }))]).pipe(Effect.provide(client));
        assert.deepStrictEqual(
            failures.map(({ _tag }) => _tag),
            ['IllegalArgumentError', 'SchemaError'],
        );
    }, Effect.provide(layer)),
);
