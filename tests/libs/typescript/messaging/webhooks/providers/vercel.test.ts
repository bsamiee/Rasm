import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { Vercel } from '@rasm/webhooks/providers/vercel';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Redacted } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const receiving = Receiver.make({ endpoint: Vercel, secrets: [Redacted.make('vercel-secret')] });
const signed = HttpClientRequest.post('https://hooks.test/vercel', { headers: { 'x-vercel-signature': '9c3b099dfa5c6bf2141978e1c2f48429f2c2c30f' } }).pipe(HttpClientRequest.bodyText('{"id":"uev_1","type":"deployment.created","createdAt":1700000000000,"payload":{"deploymentId":"dpl_1"}}', 'application/json'));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'accepts an event under its signature (independent Python hmac) and keys the delivery by event id',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_000_000);
        const { id, event } = yield* (yield* receiving).verify(HttpServerRequest.fromClientRequest(signed));
        assert.strictEqual(id, 'uev_1');
        assertSome(Vercel.eventTypeOf(event), 'deployment.created');
        assert.deepStrictEqual(event, { id: 'uev_1', type: 'deployment.created', createdAt: DateTime.makeUnsafe('2023-11-14T22:13:20.000Z'), payload: { deploymentId: 'dpl_1' } });
    }, Effect.provide(layer)),
);

it.effect(
    'refuses an event created more than 5 minutes ago although its signature carries no time',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_301_000);
        const failure = yield* Effect.flip((yield* receiving).verify(HttpServerRequest.fromClientRequest(signed)));
        assertInstanceOf(failure, HttpSecurityError);
        assert.strictEqual(failure.reason._tag, 'Stale');
    }, Effect.provide(layer)),
);
