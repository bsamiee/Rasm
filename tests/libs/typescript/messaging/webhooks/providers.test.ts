import { hash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { EgressPolicy } from '@rasm/http/policy/egress';
import type { Endpoint } from '@rasm/webhooks/endpoint';
import { CloudEvents } from '@rasm/webhooks/providers/cloudevents';
import { Cloudflare } from '@rasm/webhooks/providers/cloudflare';
import { CloudflareStream } from '@rasm/webhooks/providers/cloudflare-stream';
import { Discord } from '@rasm/webhooks/providers/discord';
import { Doppler } from '@rasm/webhooks/providers/doppler';
import { GitHub } from '@rasm/webhooks/providers/github';
import { GitLab } from '@rasm/webhooks/providers/gitlab';
import { Linear } from '@rasm/webhooks/providers/linear';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Pulumi } from '@rasm/webhooks/providers/pulumi';
import { Shopify } from '@rasm/webhooks/providers/shopify';
import { Slack } from '@rasm/webhooks/providers/slack';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Twilio } from '@rasm/webhooks/providers/twilio';
import { Vercel } from '@rasm/webhooks/providers/vercel';
import { Array, DateTime, Effect, Layer, Option, type Record, Redacted, Ref, Schema, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { FetchHttpClient, Headers, HttpClient, HttpClientRequest, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { outcome } from '#/outcome';
import { serve } from '#/serve';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const parseJson = Schema.decodeOption(Schema.fromJsonString(Schema.Json));
const wireOf = (text: string) => Option.getOrElse(parseJson(text), () => text);

const rewrite = Effect.fnUntraced(function* <S extends Schema.Top, K, R>(endpoint: Endpoint<S, K, R>, wire: string) {
    const event = yield* Schema.decodeEffect(endpoint.codec())(encoder.encode(wire));
    const wireOutput = decoder.decode(yield* Schema.encodeEffect(endpoint.codec())(event));
    return { endpointValues: [endpoint.eventType?.(event, Headers.empty), endpoint.deliveryId?.(event, Headers.empty), endpoint.handshake?.(event)], wireOutput: wireOf(wireOutput) };
});

const exchange = Effect.fnUntraced(function* <S extends Schema.Top, K, R>(
    endpoint: Endpoint<S, K, R>,
    secret: K,
    signatureHeaders: Record.ReadonlyRecord<string, string>,
    wire: string,
    { url = 'https://hooks.test/in', headers = {} }: { readonly url?: string; readonly headers?: Record.ReadonlyRecord<string, string> } = {},
) {
    const [receiver, { sign }] = yield* Effect.all([endpoint.receiver({ secrets: [secret] }), endpoint.scheme.loadSigner([secret])]);
    const request = HttpClientRequest.post(url, { headers }).pipe(HttpClientRequest.bodyText(wire, endpoint.contentType));
    const delivery = yield* receiver.verify(HttpServerRequest.fromClientRequest(HttpClientRequest.setHeaders(request, signatureHeaders)));
    const signedRequest = yield* sign(request, { nonce: 'delivery-1' });
    const { wireOutput } = yield* rewrite(endpoint, wire);
    return { delivery, outgoing: { signature: Struct.pick(signedRequest.headers, Struct.keys(signatureHeaders)), wire: wireOutput }, incoming: { signature: signatureHeaders, wire: wireOf(wire) } };
});

const staleness = Effect.fnUntraced(function* <S extends Schema.Top, K, R>(endpoint: Endpoint<S, K, R>, secret: K, signatureHeaders: Record.ReadonlyRecord<string, string>, wire: string, offsets: readonly number[]) {
    const receiver = yield* endpoint.receiver({ secrets: [secret] });
    const request = HttpServerRequest.fromClientRequest(HttpClientRequest.post('https://hooks.test/in', { headers: signatureHeaders }).pipe(HttpClientRequest.bodyText(wire, endpoint.contentType)));
    return yield* Effect.forEach(offsets, (seconds) => Effect.andThen(TestClock.setTime(DateTime.toEpochMillis(signedAt) + seconds * 1000), outcome(receiver.verify(request))));
});

// --- [FIXTURES] ------------------------------------------------------------------------

const signedAt = DateTime.makeUnsafe('2023-11-14T22:13:20.000Z');
const services = Layer.merge(layer, FetchHttpClient.layer);
const paddle = [
    Paddle,
    Redacted.make('paddle-secret'),
    { 'paddle-signature': 'ts=1700000000;h1=0c32ccc2dd0489634ad16dedfa2997cf09d70ac56d1e5cb194579a1133687676' },
    '{"event_id":"evt_paddle_1","event_type":"transaction.completed","notification_id":"ntf_1","occurred_at":"2023-11-14T22:13:20.000Z","data":{"id":"txn_1"}}',
] as const;
const linear = [
    Linear,
    Redacted.make('linear-secret'),
    { 'linear-signature': '66a183c2cf74856fe538b13ccdf2010114cc050ea59c6079c2f148ef4c8c506d' },
    '{"type":"Issue","action":"create","data":{"id":"iss-1"},"actor":null,"updatedFrom":null,"url":null,"organizationId":"org-1","webhookId":"wh-1","createdAt":"2023-11-14T22:13:20.000Z","webhookTimestamp":1700000000000}',
] as const;
const vercel = [Vercel, Redacted.make('vercel-secret'), { 'x-vercel-signature': '9c3b099dfa5c6bf2141978e1c2f48429f2c2c30f' }, '{"id":"uev_1","type":"deployment.created","createdAt":1700000000000,"payload":{"deploymentId":"dpl_1"}}'] as const;
const fixture = '{"fixture": "café", "count": 17}\n';

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DELIVERIES]

it.effect.each([
    {
        provider: 'Twilio, published form (https://www.twilio.com/docs/usage/security)',
        exchanged: exchange(Twilio, Redacted.make('12345'), { 'x-twilio-signature': 'L/OH5YylLD5NRKLltdqwSvS0BnU=' }, 'Digits=1234&To=%2B18005551212&From=%2B14158675310&Caller=%2B14158675310&CallSid=CA1234567890ABCDE', {
            url: 'https://example.com/myapp.php?foo=1&bar=2',
            headers: { 'i-twilio-idempotency-token': 'tw-1' },
        }),
        expected: { providerId: Option.some('tw-1'), type: Option.none(), event: { Digits: '1234', To: '+18005551212', From: '+14158675310', Caller: '+14158675310', CallSid: 'CA1234567890ABCDE' } },
    },
    {
        provider: 'GitHub, its published secret over a push (Python hmac)',
        exchanged: exchange(GitHub, Redacted.make("It's a Secret to Everybody"), { 'x-hub-signature-256': 'sha256=81d4467cd711960fd12573cf2634e52051154994c8a653ef482b05d43eaa24bd' }, '{"ref":"refs/heads/main","after":"6dcb09b5b57875f334f61aebed695e2e4193db5e"}', { headers: { 'x-github-event': 'push' } }),
        expected: { type: Option.some('push'), event: { ref: 'refs/heads/main', after: '6dcb09b5b57875f334f61aebed695e2e4193db5e' } },
    },
    {
        provider: 'Shopify (Python hmac)',
        exchanged: exchange(Shopify, Redacted.make('shopify-fixture-secret'), { 'x-shopify-hmac-sha256': 'Wwdzc0FbYx/va83gNIp16P/cfL2n9ruTgHTrEbNAdKs=', 'x-shopify-webhook-id': 'delivery-1' }, fixture, { headers: { 'x-shopify-topic': 'products/update' } }),
        expected: { providerId: Option.some('delivery-1'), type: Option.some('products/update') },
    },
    {
        provider: 'Shopify Events (Python hmac)',
        exchanged: exchange(Shopify, Redacted.make('shopify-fixture-secret'), { 'shopify-hmac-sha256': 'Wwdzc0FbYx/va83gNIp16P/cfL2n9ruTgHTrEbNAdKs=' }, fixture, { headers: { 'shopify-topic': 'Product', 'shopify-action': 'update', 'shopify-webhook-id': 'delivery-1' } }),
        expected: { providerId: Option.some('delivery-1'), type: Option.some('Product/update') },
    },
    {
        provider: 'Pulumi (Python hmac)',
        exchanged: exchange(Pulumi, Redacted.make('pulumi-fixture-secret'), { 'pulumi-webhook-signature': 'ed561bc80ac06f67637f5c8992742e0b94333bd79af59de7932090f4eebfc668', 'pulumi-webhook-id': 'delivery-1' }, fixture, { headers: { 'pulumi-webhook-kind': 'stack_update' } }),
        expected: { type: Option.some('stack_update') },
    },
    {
        provider: 'Cloudflare notifications',
        exchanged: exchange(Cloudflare, Redacted.make('token'), { 'cf-webhook-auth': 'token' }, '{"text":"Origin is down","alert_type":"http_alert_origin_error","ts":1700000000}'),
        expected: { type: Option.some('http_alert_origin_error'), event: { text: 'Origin is down', alert_type: 'http_alert_origin_error', ts: signedAt } },
    },
    {
        provider: 'Cloudflare Stream (Python hmac)',
        exchanged: exchange(CloudflareStream, Redacted.make('stream-secret'), { 'webhook-signature': 'time=1700000000,sig1=f2732cf1b5fd079cf020e274533162718d93d10f5fef644f3e95abb8d16c0c8f' }, '{"uid":"6b9e68b07dfee8cc2d116e4c51d6a957","readyToStream":true,"status":{"state":"ready"}}'),
        expected: { type: Option.some('ready') },
    },
    { provider: 'Paddle (Python hmac)', exchanged: exchange(...paddle), expected: { id: 'evt_paddle_1', type: Option.some('transaction.completed') } },
    { provider: 'Linear (Python hmac)', exchanged: exchange(...linear), expected: { type: Option.some('Issue.create') } },
    { provider: 'Vercel (Python hmac)', exchanged: exchange(...vercel), expected: { id: 'uev_1', type: Option.some('deployment.created'), event: { id: 'uev_1', type: 'deployment.created', createdAt: signedAt, payload: { deploymentId: 'dpl_1' } } } },
    {
        provider: 'Stripe (Python hmac)',
        exchanged: exchange(
            Stripe,
            Redacted.make('stripe-secret'),
            { 'stripe-signature': 't=1700000000,v1=51b7a448bdb6aa1de49496346a4578b6809fa335ab861642854a928fc1797efa' },
            '{"id":"evt_stripe_1","object":"event","api_version":"2026-01-01","created":1700000000,"data":{"object":{"id":"pi_1"}},"livemode":false,"pending_webhooks":1,"request":null,"type":"payment_intent.succeeded"}',
        ),
        expected: { id: 'evt_stripe_1', type: Option.some('payment_intent.succeeded') },
    },
    {
        provider: 'Doppler (Python hmac)',
        exchanged: exchange(
            Doppler,
            Redacted.make('doppler-secret'),
            { 'x-doppler-signature': 'sha256=d90ae88c7466d76373b61476996a6b1c9eafbe2c541b8a7d8eb25061bd59e419' },
            '{"type":"config.secrets.update","config":{"name":"prd","root":true,"locked":false,"initial_fetch_at":null,"last_fetch_at":"2023-11-14T22:13:20.000Z","created_at":"2023-11-14T22:13:20.000Z","environment":"prd","project":"app","slug":"slug"},"project":{"id":"app","slug":"app","name":"App","description":null,"created_at":"2023-11-14T22:13:20.000Z"},"workplace":{"id":"wp_1","name":"Workspace"},"diff":{"added":["NEW_KEY"],"removed":["OLD_KEY"],"updated":["API_URL"]}}',
        ),
        expected: { type: Option.some('config.secrets.update') },
    },
])(
    'reads a delivery of $provider, and writes the same event under the same signature',
    Effect.fnUntraced(function* ({ exchanged, expected }) {
        yield* TestClock.setTime(DateTime.toEpochMillis(signedAt));
        const { delivery, outgoing, incoming } = yield* exchanged;
        assert.deepInclude<object>(delivery, expected);
        assert.deepStrictEqual<unknown>(outgoing, incoming);
    }, Effect.provide(services)),
);

it.effect.each([
    { provider: 'Linear', answers: staleness(...linear, [-61, -60, 60, 61]) },
    { provider: 'Paddle', answers: staleness(...paddle, [-6, -5, 5, 6]) },
    { provider: 'Vercel', answers: staleness(...vercel, [-301, -300, 300, 301]) },
])(
    'refuses a $provider delivery one second past the age it allows',
    Effect.fnUntraced(function* ({ answers }) {
        assert.deepStrictEqual(yield* answers, ['Stale', 'accepted', 'accepted', 'Stale']);
    }, Effect.provide(services)),
);

// --- [HANDSHAKES]

it.effect(
    'answers the signed url_verification of Slack (Python hmac) with its challenge and hands nothing on',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(DateTime.toEpochMillis(signedAt));
        const base = yield* serve(Slack.layerReceiver({ path: '/in', secrets: [Redacted.make('slack-secret')], handle: () => Effect.die('handshake reached the handler') }));
        const request = HttpClientRequest.post(new URL('/in', base), { headers: { 'x-slack-request-timestamp': '1700000000', 'x-slack-signature': 'v0=694351ef955b2cc2b543cade5191cf7e9dccabeaf0a219bf02b178b3fcf8823b' } });
        const response = yield* request.pipe(HttpClientRequest.bodyText('{"type":"url_verification","token":"tok","challenge":"slack-challenge-99"}', 'application/json'), HttpClient.execute);
        assert.deepStrictEqual([response.status, yield* response.json], [200, { challenge: 'slack-challenge-99' }]);
    }, Effect.provide(services)),
);

it.effect(
    'answers the signed ping of Discord with 204 and hands nothing on',
    Effect.fnUntraced(function* () {
        const { privateKey, publicKey } = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const base = yield* serve(Discord.layerReceiver({ path: '/in', secrets: [publicKey], handle: () => Effect.die('ping reached the handler') }));
        const { sign } = yield* Discord.scheme.loadSigner([privateKey]);
        const ping = HttpClientRequest.post(new URL('/in', base)).pipe(HttpClientRequest.bodyText('{"version":1,"application_id":"app-1","type":0}', 'application/json'));
        assert.strictEqual((yield* HttpClient.execute(yield* sign(ping, { nonce: 'ping' }))).status, 204);
    }, Effect.provide(services)),
);

// --- [EVENTS]

it.effect.each([
    { event: 'app_mention', id: 'Ev1', wire: '{"type":"event_callback","token":"tok","api_app_id":"A1","event_id":"Ev1","event_time":1700000000,"event":{"type":"app_mention","user":"U1"},"team_id":null,"enterprise_id":"E123"}', read: (wire: string) => rewrite(Slack, wire) },
    { event: 'app_rate_limited', id: undefined, wire: '{"type":"app_rate_limited","token":"tok","team_id":"T1","api_app_id":"A1","minute_rate_limited":1700000000}', read: (wire: string) => rewrite(Slack, wire) },
    { event: 'IssueSLA.breach', id: undefined, wire: '{"type":"IssueSLA","action":"breach","issueData":{"id":"iss-2"},"url":null,"organizationId":"org-1","webhookId":"wh-1","createdAt":"2023-11-14T22:13:20.000Z","webhookTimestamp":1700000000000}', read: (wire: string) => rewrite(Linear, wire) },
    { event: 'APPLICATION_AUTHORIZED', id: undefined, wire: '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_AUTHORIZED","timestamp":"2023-11-14T22:13:20.000Z","data":null}}', read: (wire: string) => rewrite(Discord, wire) },
    { event: 'APPLICATION_DEAUTHORIZED', id: undefined, wire: '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_DEAUTHORIZED","timestamp":"2023-11-14T22:13:20.000Z"}}', read: (wire: string) => rewrite(Discord, wire) },
    {
        event: 'PermissionChange.update',
        id: undefined,
        wire: '{"type":"PermissionChange","action":"update","appUserId":"u-1","oauthClientId":"c-1","addedTeamIds":["t-1"],"removedTeamIds":["t-2"],"canAccessAllPublicTeams":false,"organizationId":"org-1","webhookId":"wh-1","createdAt":"2023-11-14T22:13:20.000Z","webhookTimestamp":1700000000000}',
        read: (wire: string) => rewrite(Linear, wire),
    },
    {
        event: 'v2.core.account.updated',
        id: 'evt_test_65UIRNU7G1XbhCfOim416TgmEI4ASQ3jHxXt8RFwXoeVwO',
        wire: '{"id":"evt_test_65UIRNU7G1XbhCfOim416TgmEI4ASQ3jHxXt8RFwXoeVwO","object":"v2.core.event","type":"v2.core.account.updated","livemode":false,"created":"2026-03-09T13:00:28.435Z","context":null,"reason":{"type":"request","request":{"id":"req_v2y9y15XqG3Futmjg","idempotency_key":"ik_TgmEI3jHxXt8RFw4jS7ve2QcAReDQWBjPAkAEUm"}},"related_object":{"id":"acct_1T93Q4Pmpb34Vto6","type":"v2.core.account","url":"/v2/core/accounts/acct_1T93Q4Pmpb34Vto6"}}',
        read: (wire: string) => rewrite(Stripe, wire),
    },
])(
    'names $event, its id and no handshake, and writes it back as it came',
    Effect.fnUntraced(function* ({ event, id, wire, read }) {
        assert.deepStrictEqual<unknown>(yield* read(wire), { endpointValues: [event, id, undefined], wireOutput: wireOf(wire) });
    }),
);

it.effect.each([
    { mode: 'a structured event', headers: { 'content-type': 'application/cloudevents+json' }, wire: '{"specversion":"1.0","id":"ce-2","source":"/orders","type":"com.example.order","data":{"tracking":"TRK-1"}}', id: 'ce-2', type: 'com.example.order', ids: ['ce-2'] },
    { mode: 'a structured event of any media type, where told to', requireContentType: false, headers: { 'content-type': 'text/plain' }, wire: '{"specversion":"1.0","id":"ce-2","source":"/orders","type":"com.example.order","data":{"tracking":"TRK-1"}}', id: 'ce-2', type: 'com.example.order', ids: ['ce-2'] },
    { mode: 'a binary event', headers: { 'content-type': 'application/json', 'ce-specversion': '1.0', 'ce-id': 'ce-2', 'ce-source': '/orders', 'ce-type': 'com.example.order' }, wire: '{"tracking":"TRK-1"}', id: 'ce-2', type: 'com.example.order', ids: ['ce-2'] },
    {
        mode: 'a batch',
        headers: { 'content-type': 'application/cloudevents-batch+json' },
        wire: '[{"specversion":"1.0","id":"ce-2","source":"/orders","type":"com.example.order","data":{"tracking":"TRK-1"}},{"specversion":"1.0","id":"ce-3","source":"/orders","type":"com.example.refund","data":{"tracking":"TRK-1"}}]',
        id: undefined,
        type: undefined,
        ids: ['ce-2', 'ce-3'],
    },
])(
    'reads $mode of CloudEvents under its token, and what it writes itself (https://github.com/cloudevents/spec/blob/v1.0.2/cloudevents/bindings/http-protocol-binding.md)',
    Effect.fnUntraced(function* ({ headers, wire, id, type, ids, requireContentType }) {
        const deliveries = yield* Ref.make<readonly object[]>([]);
        const secrets = [Redacted.make('token')] as const;
        const base = yield* serve(
            CloudEvents.layerReceiver({ path: '/in', secrets, requireContentType, handle: (delivery) => Ref.update(deliveries, Array.append<object>({ id: delivery.id, type: Option.getOrUndefined(delivery.type), events: delivery.event.map((event) => [event.id, Option.getOrUndefined(event.data)]) })) }),
        );
        const send = (token: string) => HttpClient.execute(HttpClientRequest.post(new URL('/in', base), { headers: { authorization: `Bearer ${token}` } }).pipe(HttpClientRequest.bodyText(wire), HttpClientRequest.setHeaders(headers)));
        assert.deepStrictEqual([(yield* send('token')).status, (yield* send('stranger')).status], [204, 401]);
        const events = yield* CloudEvents.decode(Headers.fromInput(headers), encoder.encode(wire));
        yield* (yield* CloudEvents.sender({ secrets, egress: EgressPolicy.permissive })).deliver({ url: new URL('/in', base) }, { event: events });
        const expectedDelivery = { type, events: ids.map((name) => [name, { tracking: 'TRK-1' }]) };
        const [incoming, outgoing] = yield* Ref.get(deliveries);
        assert.deepStrictEqual<unknown>(incoming, { id: id ?? hash('sha256', wire), ...expectedDelivery });
        assert.deepInclude<object>(outgoing ?? {}, expectedDelivery);
    }, Effect.provide(services)),
);

it.effect(
    'reads a GitLab delivery under its signing token and names it by its header',
    Effect.fnUntraced(function* () {
        const secret = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
        const [receiver, { sign }] = yield* Effect.all([GitLab.receiver({ secrets: [secret] }), GitLab.scheme.loadSigner([secret])]);
        const request = HttpClientRequest.post('https://hooks.test/in', { headers: { 'x-gitlab-event': 'Push Hook' } }).pipe(HttpClientRequest.bodyText('{"object_kind":"push"}', 'application/json'));
        const { id, type } = yield* receiver.verify(HttpServerRequest.fromClientRequest(yield* sign(request, { nonce: 'gl-1' })));
        assert.deepStrictEqual([id, type], ['gl-1', Option.some('Push Hook')]);
    }, Effect.provide(services)),
);

it.effect.each([
    { credentials: 'its secret token alone', token: 'gitlab-secret-token', signature: undefined, secretSet: 'both', answer: 'accepted' },
    { credentials: 'another secret token', token: 'another-token', signature: undefined, secretSet: 'both', answer: 'Mismatch' },
    { credentials: 'its secret token beside a forged signature', token: 'gitlab-secret-token', signature: 'v1,AAAA', secretSet: 'both', answer: 'Mismatch' },
    { credentials: 'a secret token to a receiver that holds a signing token alone', token: 'gitlab-secret-token', signature: undefined, secretSet: 'signing', answer: 'Unsigned' },
    { credentials: 'both to a receiver that holds the secret token alone', token: 'gitlab-secret-token', signature: 'v1,AAAA', secretSet: 'token', answer: 'accepted' },
] as const)(
    'answers $answer to a GitLab delivery with $credentials',
    Effect.fnUntraced(function* ({ token, signature, secretSet, answer }) {
        const signing = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
        const secret = Redacted.make('gitlab-secret-token');
        const receiver = yield* GitLab.receiver({ secrets: ({ both: [signing, secret], signing: [signing], token: [secret] } as const)[secretSet] });
        yield* TestClock.setTime(DateTime.toEpochMillis(signedAt));
        const request = HttpClientRequest.post('https://hooks.test/in', { headers: { 'x-gitlab-event': 'Push Hook', 'x-gitlab-token': token, 'webhook-id': 'gl-1', 'webhook-timestamp': '1700000000', 'webhook-signature': signature } });
        assert.strictEqual(yield* outcome(receiver.verify(HttpServerRequest.fromClientRequest(HttpClientRequest.bodyText(request, '{"object_kind":"push"}', 'application/json')))), answer);
    }, Effect.provide(services)),
);

it.effect.each([
    { provider: 'GitHub', endpoint: GitHub },
    { provider: 'GitLab', endpoint: GitLab },
])(
    'hands on a delivery of 25 MB, the most $provider sends',
    Effect.fnUntraced(function* ({ endpoint }) {
        const secret = Redacted.make('whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw');
        const commits = 'a'.repeat(25_000_000 - '{"commits":""}'.length);
        const base = yield* serve(endpoint.layerReceiver({ path: '/in', secrets: [secret], handle: ({ event }) => Effect.succeed(HttpServerResponse.empty({ status: event['commits'] === commits ? 202 : 400 })) }));
        const { sign } = yield* endpoint.scheme.loadSigner([secret]);
        const request = HttpClientRequest.post(new URL('/in', base)).pipe(HttpClientRequest.bodyJsonUnsafe({ commits }));
        assert.strictEqual((yield* HttpClient.execute(yield* sign(request, { nonce: 'largest' }))).status, 202);
    }, Effect.provide(services)),
);

const node = { nodeID: 'nFJw3SRKTM59', deviceName: 'alice-workstation1.yak-bebop.ts.net', managedBy: 'alice@example.com', actor: 'alice@example.com', url: 'https://console.tailscale.com/admin/machines/100.12.345.67' };

it.effect.each([
    { events: [['nodeCreated', node]], tags: ['Node'], type: 'nodeCreated' },
    { events: [['nodeCreated', { nodeID: node.nodeID }]], tags: ['Other'], type: 'nodeCreated' },
    {
        events: [
            ['nodeCreated', node],
            ['nodeCreated', { ...node, nodeID: 'nKq7m2XCNTRL' }],
        ],
        tags: ['Node', 'Node'],
        type: 'nodeCreated',
    },
    {
        events: [
            ['nodeKeyExpired', { ...node, expiration: '2022-11-08T18:44:46.979Z' }],
            ['policyUpdate', { newPolicy: '{}', oldPolicy: '{}', url: node.url, actor: node.actor }],
        ],
        tags: ['KeyExpiry', 'Policy'],
        type: undefined,
    },
    {
        events: [
            ['userRoleUpdated', { user: node.actor, url: node.url, actor: node.actor, oldRoles: ['Member'], newRoles: ['Admin'] }],
            ['futureEvent', null],
            ['test', null],
            ['webhookUpdated', undefined],
        ],
        tags: ['Role', 'Other', 'Webhook', 'Webhook'],
        type: undefined,
    },
    {
        events: [
            ['subnetIPForwardingNotEnabled', null],
            ['nodeNeedsSignature', null],
            ['userCreated', null],
        ],
        tags: ['Misconfiguration', 'TailnetLock', 'User'],
        type: undefined,
    },
    { events: [], tags: [], type: undefined },
])(
    'sorts a Tailscale batch into $tags and names it by the type its events share, $type',
    Effect.fnUntraced(function* ({ events, tags, type }) {
        const wire = events.map(([name, data]) => ({ timestamp: '2022-09-21T13:59:02.949217-04:00', version: 1, tailnet: 'example.com', message: 'Documented event', type: name, data }));
        const batch = yield* Schema.decodeEffect(Tailscale.codec())(encoder.encode(encodeJson(wire)));
        assert.deepStrictEqual([batch.map(Struct.get('_tag')), Tailscale.eventType?.(batch, Headers.empty)], [tags, type]);
    }),
);
