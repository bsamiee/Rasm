import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Egress } from '@rasm/http/policy/egress';
import { Discord } from '@rasm/webhooks/providers/discord';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Schema } from 'effect';
import { Signature } from 'effect/crypto';
import { HttpClient } from 'effect/http';
import { webHandlerClient } from '#/web-handler-client';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const pingWire = '{"version":1,"application_id":"app-1","type":0}';
const decodeJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Json));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'answers a signed ping with 204 without dispatching',
    Effect.fnUntraced(function* () {
        const pair = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const [sender, receiver] = yield* Effect.all([Sender.make({ endpoint: Discord, secrets: [pair.privateKey], egress: Egress.permissive }), Receiver.make({ endpoint: Discord, secrets: [pair.publicKey] })]);
        const ping = yield* sender.buildRequest('https://hooks.test/discord', { event: yield* Discord.decode(encoder.encode(pingWire)) });
        const response = yield* HttpClient.execute(ping).pipe(Effect.provide(webHandlerClient(receiver.receive(() => Effect.die('ping reached the handler')))));
        assert.strictEqual(response.status, 204);
    }, Effect.provide(layer)),
);

it.effect(
    'reads a ping without an event type and writes it back without its tag',
    Effect.fnUntraced(function* () {
        const ping = yield* Discord.decode(encoder.encode(pingWire));
        assert.deepStrictEqual(ping, { _tag: 'Ping', version: 1, application_id: 'app-1', type: 0 });
        assertNone(Discord.eventTypeOf(ping));
        assert.deepStrictEqual(yield* decodeJson(decoder.decode(yield* Discord.encode(ping))), yield* decodeJson(pingWire));
    }),
);

it.effect.each([
    { label: 'object data', type: 'APPLICATION_AUTHORIZED', wire: '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_AUTHORIZED","timestamp":"2026-01-01T00:00:00.000Z","data":{"user":"u1"}}}', expectedData: { data: { user: 'u1' } } },
    { label: 'null data', type: 'APPLICATION_AUTHORIZED', wire: '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_AUTHORIZED","timestamp":"2026-01-01T00:00:00.000Z","data":null}}', expectedData: { data: null } },
    { label: 'omitted data', type: 'APPLICATION_DEAUTHORIZED', wire: '{"version":1,"application_id":"app-1","type":1,"event":{"type":"APPLICATION_DEAUTHORIZED","timestamp":"2026-01-01T00:00:00.000Z"}}', expectedData: {} },
])(
    'reads $type with $label',
    Effect.fnUntraced(function* ({ type, wire, expectedData }) {
        const event = yield* Discord.decode(encoder.encode(wire));
        assert.deepStrictEqual(event, { _tag: 'Event', version: 1, application_id: 'app-1', type: 1, event: { type, timestamp: DateTime.makeUnsafe('2026-01-01T00:00:00.000Z'), ...expectedData } });
        assertSome(Discord.eventTypeOf(event), type);
        assertNone(Discord.handshakeOf(event));
    }),
);
