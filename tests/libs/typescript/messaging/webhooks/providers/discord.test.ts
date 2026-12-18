import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Discord } from '@rasm/webhooks/providers/discord';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Option, Schema } from 'effect';
import { Signature } from 'effect/crypto';
import { HttpClientRequest } from 'effect/http';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url } = DeliveryFixture;
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));

// --- [COMPOSITION] ---------------------------------------------------------------------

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
