import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Tailscale } from '@rasm/webhooks/providers/tailscale';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { Array, DateTime, Effect, Function, Option, Record, Redacted, Ref, Schema, Struct } from 'effect';
import { webHandlerClient } from '#/web-handler-client';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const secret = Redacted.make('tskey-webhook-kExample1CNTRL-0123456789abcdef');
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
    KeyExpiry: [{ ...envelope, type: 'nodeKeyExpired', data: { ...node, expiration: '2022-11-08T18:44:46.979292Z' } }],
    Policy: [{ ...envelope, type: 'policyUpdate', data: { newPolicy: '{}', oldPolicy: '{}', url: 'https://console.tailscale.com/admin/acls', actor: 'admin@example.com' } }],
    Role: [{ ...envelope, type: 'userRoleUpdated', data: { user: 'alice@example.com', url: 'https://console.tailscale.com/admin/users', actor: 'admin@example.com', oldRoles: ['Member'], newRoles: ['Member', 'IT admin'] } }],
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Record.toEntries(samples))(
    'decodes the Tailscale %s wire event family',
    Effect.fnUntraced(function* ([tag, rows]) {
        const events = yield* Tailscale.decode(encoder.encode(yield* encodeJson(rows)));
        assert.deepStrictEqual(events.map(Struct.get('_tag')), rows.map(Function.constant(tag)));
        assert.deepStrictEqual(events.map(Struct.get('type')), rows.map(Struct.get('type')));
        assert.deepStrictEqual(events.map(Struct.get('timestamp')), rows.map(Function.constant(DateTime.makeUnsafe('2022-09-21T17:59:02.949Z'))));
    }),
);

it.effect(
    'delivers a whole batch in one handler call',
    Effect.fnUntraced(function* () {
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Tailscale, secrets: [secret], egress: Egress.permissive }), Receiver.make({ endpoint: Tailscale, secrets: [secret] })]);
        const batch = yield* Tailscale.decode(encoder.encode(yield* encodeJson(Record.values(samples).flat())));
        const deliveries = yield* Ref.make(Array.empty<Parameters<Parameters<typeof receiver.receive>[0]>[0]>());
        const client = webHandlerClient(receiver.receive((incoming) => Ref.update(deliveries, Array.append(incoming))));
        const response = yield* sender.deliver('https://hooks.test/tailscale', { id: 'derived', event: batch }).pipe(Effect.provide(client));
        const received = yield* Ref.get(deliveries);
        assert.strictEqual(response.status, 204);
        assert.deepStrictEqual(received.map(Struct.get('event')), [batch]);
    }, Effect.provide(layer)),
);

it.effect.each([
    { label: 'a known type with incomplete data', row: { ...envelope, type: 'nodeCreated', data: { nodeID: node.nodeID } }, data: Option.some({ nodeID: node.nodeID }) },
    { label: 'null data', row: { ...envelope, type: 'test', data: null }, data: Option.none() },
    { label: 'no data', row: { ...envelope, type: 'webhookUpdated' }, data: Option.none() },
    { label: 'a key expiry', row: { ...envelope, type: 'nodeKeyExpired', data: { ...node, expiration: '2022-11-08T18:44:46.979292Z' } }, data: { ...node, expiration: DateTime.makeUnsafe('2022-11-08T18:44:46.979Z') } },
])(
    'reads the data of an event with $label',
    Effect.fnUntraced(function* ({ row, data }) {
        const events = yield* Tailscale.decode(encoder.encode(yield* encodeJson([row])));
        assert.deepStrictEqual<unknown>(events.map(Struct.get('data')), [data]);
    }),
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
    {
        label: 'mixed event types',
        rows: [
            { ...envelope, type: 'nodeCreated', data: node },
            { ...envelope, type: 'policyUpdate', data: { newPolicy: '{}', oldPolicy: '{}', url: 'https://console.tailscale.com/admin/acls', actor: 'admin@example.com' } },
        ],
        expected: Option.none(),
    },
])(
    'classifies a Tailscale $label by its shared event type, if any',
    Effect.fnUntraced(function* ({ rows, expected }) {
        const batch = yield* Tailscale.decode(encoder.encode(yield* encodeJson(rows)));
        assert.deepStrictEqual(Tailscale.eventTypeOf(batch), expected);
    }),
);
