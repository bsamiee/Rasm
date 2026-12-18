import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { Paddle } from '@rasm/webhooks/providers/paddle';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Redacted } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const receiving = Receiver.make({ endpoint: Paddle, secrets: [Redacted.make('paddle-secret')] });
const signed = HttpClientRequest.post('https://hooks.test/paddle', { headers: { 'paddle-signature': 'ts=1700000000;h1=0c32ccc2dd0489634ad16dedfa2997cf09d70ac56d1e5cb194579a1133687676' } }).pipe(
    HttpClientRequest.bodyText('{"event_id":"evt_paddle_1","event_type":"transaction.completed","notification_id":"ntf_1","occurred_at":"2023-11-14T22:13:20.000Z","data":{"id":"txn_1"}}', 'application/json'),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([1_699_999_995_000, 1_700_000_005_000])(
    'accepts a delivery signed 5 seconds away from %d (independent Python hmac) and keys it by event id',
    Effect.fnUntraced(function* (now) {
        yield* TestClock.setTime(now);
        const { id, event } = yield* (yield* receiving).verify(HttpServerRequest.fromClientRequest(signed));
        assert.strictEqual(id, 'evt_paddle_1');
        assertSome(Paddle.eventTypeOf(event), 'transaction.completed');
        assert.deepStrictEqual(event, { event_id: 'evt_paddle_1', event_type: 'transaction.completed', notification_id: 'ntf_1', occurred_at: DateTime.makeUnsafe('2023-11-14T22:13:20.000Z'), data: { id: 'txn_1' } });
    }, Effect.provide(layer)),
);

it.effect.each([1_699_999_994_000, 1_700_000_006_000])(
    'refuses a delivery signed 6 seconds away from %d as stale',
    Effect.fnUntraced(function* (now) {
        yield* TestClock.setTime(now);
        const failure = yield* Effect.flip((yield* receiving).verify(HttpServerRequest.fromClientRequest(signed)));
        assertInstanceOf(failure, HttpSecurityError);
        assert.strictEqual(failure.reason._tag, 'Stale');
    }, Effect.provide(layer)),
);
