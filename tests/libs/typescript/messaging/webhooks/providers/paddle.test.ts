import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Redacted } from 'effect';
import { HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url } = DeliveryFixture;
const providerSecret = Redacted.make('provider-secret');
const now = 1_700_000_000_000;

// --- [COMPOSITION] ---------------------------------------------------------------------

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
