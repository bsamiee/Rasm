import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Doppler } from '@rasm/webhooks/providers/doppler';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Option, Redacted } from 'effect';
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
