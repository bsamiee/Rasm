import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Linear } from '@rasm/webhooks/providers/linear';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Option, Redacted, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url } = DeliveryFixture;
const providerSecret = Redacted.make('provider-secret');
const now = 1_700_000_000_000;
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { type: 'Issue', action: 'create', data: { id: 'iss-1' }, actor: null, updatedFrom: null, url: null },
    { type: 'IssueSLA', action: 'breach', issueData: { id: 'iss-2' }, url: null },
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
        const staleLinearBytes = yield* Linear.encode({ action: 'create', type: 'Issue', createdAt: DateTime.makeUnsafe(now), data: { id: 'iss_1' }, actor: null, updatedFrom: null, url: null, organizationId: 'org_1', webhookTimestamp: DateTime.makeUnsafe(now - 120_000), webhookId: 'wh_1' });
        assert.strictEqual(yield* Fixture.verdict(linearReceiver, yield* linearSender.sign(Fixture.post(staleLinearBytes, url), 'lin_1')), 'Stale');
    }, Effect.provide(layer)),
);
