import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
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
import { CloudEvent, HTTP } from 'cloudevents';
import { DateTime, Effect, Function, Option, Queue, Record, Redacted, Schema, Struct } from 'effect';
import { Signature } from 'effect/crypto';
import { Headers, HttpClient, HttpClientRequest, HttpServerRequest, ProblemDetails } from 'effect/http';
import { TestClock } from 'effect/testing';
import { DeliveryFixture } from '#/delivery-fixture';
import { Fixture } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport } = DeliveryFixture;
const providerSecret = Redacted.make('provider-secret');
const now = 1_700_000_000_000;
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));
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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each(Record.toEntries(samples))(
    'decodes the Tailscale %s event family',
    Effect.fnUntraced(function* ([tag, rows]) {
        const events = yield* Tailscale.decode(Fixture.encoder.encode(yield* encodeJson(rows)));
        assert.deepStrictEqual(events.map(Struct.get('_tag')), rows.map(Function.constant(tag)));
        assert.deepStrictEqual(events.map(Struct.get('type')), rows.map(Struct.get('type')));
    }),
);

it.effect(
    'delivers the complete Tailscale batch as one handler invocation',
    Effect.fnUntraced(function* () {
        const secret = Redacted.make(Fixture.vectors.tailscale.secret);
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Tailscale, secrets: [secret], egress: Egress.permissive }), Receiver.make({ endpoint: Tailscale, secrets: [secret] })]);
        const batch = yield* Schema.decodeEffect(Tailscale.payload)(Record.values(samples).flat());
        const deliveries = yield* Queue.unbounded<Parameters<Parameters<typeof receiver.receive>[0]>[0]>();
        const client = transport(receiver.receive((incoming) => Queue.offer(deliveries, incoming)));
        const response = yield* sender.deliver(url, { id: 'derived', event: batch }).pipe(Effect.provide(client));
        const received = yield* Queue.clear(deliveries);
        assert.strictEqual(response.status, 204);
        assert.deepStrictEqual(received.map(Struct.get('event')), [batch]);
        assert.deepStrictEqual(Tailscale.eventTypeOf(batch), Option.none());
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'empty batch', rows: [], expected: Option.none() },
    { label: 'single event', rows: [{ ...envelope, type: 'nodeCreated', data: node }], expected: Option.some('nodeCreated') },
    {
        label: 'multiple events of one type',
        rows: [
            { ...envelope, type: 'nodeCreated', data: node },
            { ...envelope, type: 'nodeCreated', data: { ...node, nodeID: 'different-node' } },
        ],
        expected: Option.some('nodeCreated'),
    },
])(
    'classifies a Tailscale $label by a shared event type, if any',
    Effect.fnUntraced(function* ({ rows, expected }) {
        const batch = yield* Tailscale.decode(Fixture.encoder.encode(yield* encodeJson(rows)));
        assert.deepStrictEqual(Tailscale.eventTypeOf(batch), expected);
    }),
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
    { label: 'invalid UTF-8', bytes: Fixture.invalidUtf8Json, limit: '1 MiB', media: 'application/json', status: 400 },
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
        assert.strictEqual(Option.getOrUndefined(Headers.get(response.headers, 'content-type'))?.split(';')[0], ProblemDetails.contentType);
        assert.deepInclude(yield* response.json, { type: ProblemDetails.blankType, status: 415 });
    }, Effect.provide(layer)),
);

it.effect(
    'answers Slack URL verification without dispatching an event',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [slackSender, slackReceiver] = yield* Effect.all([Sender.make({ endpoint: Slack, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Slack, secrets: [providerSecret] })]);
        const slackHandler = yield* slackReceiver.toWebHandler(() => Effect.die('handshake must bypass handler'));
        const slackReq = yield* slackSender.buildRequest(url, { event: { type: 'url_verification', token: 'tok', challenge: 'slack-challenge-99' } });
        const slackRes = yield* HttpClientRequest.toWeb(slackReq).pipe(Effect.flatMap((request) => Effect.promise(() => slackHandler(request))));
        assert.strictEqual(slackRes.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => slackRes.json()), { challenge: 'slack-challenge-99' });
    }, Effect.provide(layer)),
);

it.effect(
    'uses Slack event id and nested event type for callbacks',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [slackSender, slackReceiver] = yield* Effect.all([Sender.make({ endpoint: Slack, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Slack, secrets: [providerSecret] })]);
        const slackCallbackBytes = yield* Slack.encode({
            type: 'event_callback',
            token: 'tok',
            api_app_id: 'A1',
            event_id: 'Ev1',
            event_time: DateTime.makeUnsafe(now),
            event: { type: 'app_mention', user: 'U1' },
            team_id: null,
            enterprise_id: 'E123',
        });
        const slackRateLimitedBytes = yield* Slack.encode({ type: 'app_rate_limited', token: 'tok', team_id: 'T1', api_app_id: 'A1', minute_rate_limited: DateTime.makeUnsafe(now) });
        const [callbackSigned, rateLimitedSigned] = yield* Effect.all([slackSender.sign(Fixture.post(slackCallbackBytes, url), 'ignored'), slackSender.sign(Fixture.post(slackRateLimitedBytes, url), 'ignored')]);
        const [slackCallback, slackRateLimited] = yield* Effect.all([slackReceiver.verify(HttpServerRequest.fromClientRequest(callbackSigned)), slackReceiver.verify(HttpServerRequest.fromClientRequest(rateLimitedSigned))]);
        assert.deepStrictEqual([slackCallback.id, Slack.eventTypeOf(slackCallback.event), Slack.handshakeOf(slackCallback.event), Slack.eventTypeOf(slackRateLimited.event)], ['Ev1', Option.some('app_mention'), Option.none(), Option.some('app_rate_limited')]);
    }, Effect.provide(layer)),
);

it.effect(
    'answers Discord ping without dispatching an event',
    Effect.fnUntraced(function* () {
        const sigService = yield* Signature.Signature;
        const discordPair = yield* sigService.generateKeyPair(Signature.ed25519);
        const [discordSender, discordReceiver] = yield* Effect.all([Sender.make({ endpoint: Discord, secrets: [discordPair.privateKey], egress: Egress.permissive }), Receiver.make({ endpoint: Discord, secrets: [discordPair.publicKey] })]);
        const discordHandler = yield* discordReceiver.toWebHandler(() => Effect.die('ping must bypass handler'));
        const discordReq = yield* discordSender.buildRequest(url, { event: { _tag: 'Ping', version: 1, application_id: 'app-1', type: 0 } });
        const discordRes = yield* HttpClientRequest.toWeb(discordReq).pipe(Effect.flatMap((request) => Effect.promise(() => discordHandler(request))));
        assert.strictEqual(discordRes.status, 204);
    }, Effect.provide(layer)),
);

it.effect.each([
    { type: 'APPLICATION_AUTHORIZED', data: { data: { user: 'u1' } } },
    { type: 'APPLICATION_AUTHORIZED', data: { data: null } },
    { type: 'APPLICATION_DEAUTHORIZED', data: {} },
])(
    'preserves the Discord $type event with data $data',
    Effect.fnUntraced(function* ({ type, data }) {
        const discordEnvelope = { version: 1, application_id: 'app-1', type: 1 } as const;
        const timestamp = '2026-01-01T00:00:00.000Z';
        const decoded = yield* Discord.decode(Fixture.encoder.encode(yield* encodeJson({ ...discordEnvelope, event: { type, timestamp, ...data } })));
        assert.deepStrictEqual(decoded, { ...discordEnvelope, _tag: 'Event', event: { type, timestamp: DateTime.makeUnsafe(timestamp), ...data } });
        assert.deepStrictEqual(Discord.eventTypeOf(decoded), Option.some(type));
        assert.deepStrictEqual(Discord.handshakeOf(decoded), Option.none());
    }),
);

it.effect.each([
    { type: 'Issue', action: 'create', data: { id: 'iss-1' }, actor: null, updatedFrom: null, url: null },
    { type: 'IssueSLA', action: 'breach', issueData: { id: 'iss-2' }, url: null },
    { type: 'OAuthApp', action: 'update', oauthClientId: 'oauth-1' },
    { type: 'AppUserNotification', action: 'create', appUserId: 'app-1', oauthClientId: 'oauth-2', notification: { id: 'notice-1' } },
    { type: 'PermissionChange', action: 'update', appUserId: 'app-1', oauthClientId: 'oauth-3', addedTeamIds: ['team-1'], removedTeamIds: ['team-2'], canAccessAllPublicTeams: false },
    { type: 'AgentSessionEvent', action: 'created', appUserId: 'app-2', oauthClientId: 'oauth-4', agentSession: { id: 'session-1' }, agentActivity: null, guidance: [{ body: 'guidance' }], previousComments: null, promptContext: 'context' },
] as const)(
    'decodes Linear $type.$action and retains its variant-specific fields',
    Effect.fnUntraced(function* (payload) {
        const common = { ...payload, organizationId: 'org-1', webhookId: 'wh-1' };
        const wire = { ...common, createdAt: '2023-11-14T22:13:20.000Z', webhookTimestamp: 1_700_000_001_000 };
        const event = yield* Linear.decode(Fixture.encoder.encode(yield* encodeJson(wire)));
        assert.deepStrictEqual(event, { ...common, createdAt: DateTime.makeUnsafe(now), webhookTimestamp: DateTime.makeUnsafe(1_700_000_001_000) });
        assert.deepStrictEqual(Linear.eventTypeOf(event), Option.some(`${payload.type}.${payload.action}`));
    }),
);

it.effect(
    'rejects Linear delivery when its payload timestamp is stale',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [linearSender, linearReceiver] = yield* Effect.all([Sender.make({ endpoint: Linear, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Linear, secrets: [providerSecret] })]);
        const staleLinearBytes = yield* Linear.encode({
            action: 'create',
            type: 'Issue',
            createdAt: DateTime.makeUnsafe(now),
            data: { id: 'iss_1' },
            actor: null,
            updatedFrom: null,
            url: null,
            organizationId: 'org_1',
            webhookTimestamp: DateTime.makeUnsafe(now - 120_000),
            webhookId: 'wh_1',
        });
        assert.strictEqual(yield* Fixture.verdict(linearReceiver, yield* linearSender.sign(Fixture.post(staleLinearBytes, url), 'lin_1')), 'Stale');
    }, Effect.provide(layer)),
);

it.effect(
    'uses Vercel event id and rejects stale payload timestamps',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [vercelSender, vercelReceiver] = yield* Effect.all([Sender.make({ endpoint: Vercel, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Vercel, secrets: [providerSecret] })]);
        const vercelEvent = { id: 'uev_1', type: 'deployment.created', createdAt: DateTime.makeUnsafe(now), payload: { deploymentId: 'dpl_1' } };
        const vercelBytes = yield* Vercel.encode(vercelEvent);
        const vercelVerified = yield* vercelReceiver.verify(HttpServerRequest.fromClientRequest(yield* vercelSender.sign(Fixture.post(vercelBytes, url), 'ignored')));
        const staleVercelBytes = yield* Vercel.encode({ ...vercelEvent, createdAt: DateTime.makeUnsafe(now - 400_000) });
        assert.strictEqual(vercelVerified.id, 'uev_1');
        assert.strictEqual(yield* Fixture.verdict(vercelReceiver, yield* vercelSender.sign(Fixture.post(staleVercelBytes, url), 'ignored')), 'Stale');
    }, Effect.provide(layer)),
);

it.effect(
    'uses Stripe event id and seconds-based creation timestamp',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Stripe, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Stripe, secrets: [providerSecret] })]);
        const bytes = yield* Stripe.encode({ id: 'evt_stripe_1', object: 'event', api_version: '2026-01-01', created: DateTime.makeUnsafe(now), data: { object: { id: 'pi_1' } }, livemode: false, pending_webhooks: 1, request: null, type: 'payment_intent.succeeded' });
        const signed = yield* sender.sign(Fixture.post(bytes, url), 'transport-id');
        const verified = yield* receiver.verify(HttpServerRequest.fromClientRequest(signed));
        assert.deepStrictEqual([verified.id, DateTime.toEpochSeconds(verified.event.created)], ['evt_stripe_1', 1_700_000_000]);
    }, Effect.provide(layer)),
);

it.effect(
    'uses Paddle event id and rejects deliveries beyond its tolerance',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Paddle, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Paddle, secrets: [providerSecret] })]);
        const bytes = yield* Paddle.encode({ event_id: 'evt_paddle_1', event_type: 'transaction.completed', occurred_at: DateTime.makeUnsafe(now), notification_id: 'ntf_1', data: { id: 'txn_1' } });
        const signed = yield* sender.sign(Fixture.post(bytes, url), 'transport-id');
        const verified = yield* receiver.verify(HttpServerRequest.fromClientRequest(signed));
        assert.strictEqual(verified.id, 'evt_paddle_1');
        yield* TestClock.adjust('6 seconds');
        assert.strictEqual(yield* Fixture.verdict(receiver, signed), 'Stale');
    }, Effect.provide(layer)),
);

it.effect(
    'extracts the Doppler event type and preserves its secret diff',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Doppler, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Doppler, secrets: [providerSecret] })]);
        const bytes = yield* Doppler.encode({
            type: 'config.secrets.update',
            config: { name: 'prd', root: true, locked: false, initial_fetch_at: null, last_fetch_at: null, created_at: DateTime.makeUnsafe(now), environment: 'prd', project: 'app', slug: 'slug' },
            project: { id: 'app', slug: 'app', name: 'App', description: null, created_at: DateTime.makeUnsafe(now) },
            workplace: { id: 'wp_1', name: 'Workspace' },
            diff: { added: ['NEW_KEY'], removed: [], updated: [] },
        });
        const signed = yield* sender.sign(Fixture.post(bytes, url), 'transport-id');
        const verified = yield* receiver.verify(HttpServerRequest.fromClientRequest(signed));
        assert.deepStrictEqual([Doppler.eventTypeOf(verified.event), verified.event.diff], [Option.some('config.secrets.update'), { added: ['NEW_KEY'], removed: [], updated: [] }]);
    }, Effect.provide(layer)),
);

it.effect(
    'preserves a binary CloudEvent with the CNCF structured JSON reference codec',
    Effect.fnUntraced(function* () {
        const reference = new CloudEvent({ id: 'ce-bin', source: 'https://events.example/orders', type: 'com.example.binary', datacontenttype: 'application/octet-stream', data_base64: 'AQIDBA==' });
        const wire = yield* Schema.decodeUnknownEffect(Schema.String)(HTTP.structured(reference).body);
        const decoded = yield* CloudEvents.decode(Fixture.encoder.encode(wire));
        assert.deepStrictEqual(decoded.data, Option.some(Uint8Array.from([1, 2, 3, 4])));
        const parsed = HTTP.toEvent({ headers: { 'content-type': 'application/cloudevents+json' }, body: new TextDecoder().decode(yield* CloudEvents.encode(decoded)) });
        assert(!globalThis.Array.isArray(parsed));
        assert.deepStrictEqual([parsed.id, parsed.source, parsed.type, parsed.data_base64], ['ce-bin', 'https://events.example/orders', 'com.example.binary', 'AQIDBA==']);
    }),
);

it.effect(
    'omits null CloudEvents optional attributes and rejects two data representations',
    Effect.fnUntraced(function* () {
        const base = { specversion: '1.0', id: 'ce-null', source: 'https://events.example', type: 'com.example.event' };
        const withNulls = yield* CloudEvents.decode(Fixture.encoder.encode(yield* encodeJson({ ...base, datacontenttype: null, dataschema: null, subject: null, time: null })));
        const bare = yield* CloudEvents.decode(Fixture.encoder.encode(yield* encodeJson(base)));
        assert.deepStrictEqual(withNulls, bare);
        const error = yield* CloudEvents.decode(Fixture.encoder.encode(yield* encodeJson({ ...base, data: { ok: true }, data_base64: 'AQID' }))).pipe(Effect.flip);
        assert.strictEqual(error._tag, 'SchemaError');
    }),
);

it.effect(
    'emits a CloudEvents webhook request accepted by the external structured JSON reference codec',
    Effect.fnUntraced(function* () {
        const sender = yield* Sender.make({ endpoint: CloudEvents, secrets: [Redacted.make('ce-token')], egress: Egress.permissive });
        const wire = { specversion: '1.0', id: 'ce-2', source: 'https://events.example/orders', type: 'com.example.order.shipped', time: '2026-01-01T00:00:00.000Z', data: { tracking: 'TRK-1' } };
        const event = yield* Schema.decodeEffect(CloudEvents.payload)(wire);
        const request = yield* sender.buildRequest(url, { event });
        const body = yield* HttpClientRequest.toWeb(request).pipe(Effect.flatMap((web) => Effect.promise(() => web.text())));
        const parsed = HTTP.toEvent({ headers: { ...request.headers }, body });
        assert(!globalThis.Array.isArray(parsed));
        assert.deepStrictEqual([parsed.id, parsed.source, parsed.type, parsed.time, parsed.data], [wire.id, wire.source, wire.type, wire.time, wire.data]);
    }, Effect.provide(layer)),
);
