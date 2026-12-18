import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Stripe } from '@rasm/webhooks/providers/stripe';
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
