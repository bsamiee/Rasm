import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Effect, Function, Option, Queue, Record, Redacted, Schema, Struct } from 'effect';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url, transport } = DeliveryFixture;
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));
const node = { nodeID: 'nFJw3SRKTM59', deviceName: 'alice-workstation1.yak-bebop.ts.net', managedBy: 'alice@example.com', actor: 'alice@example.com', url: 'https://console.tailscale.com/admin/machines/100.12.345.67' };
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
