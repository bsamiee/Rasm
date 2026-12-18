import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Vercel } from '@rasm/webhooks/providers/vercel';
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
