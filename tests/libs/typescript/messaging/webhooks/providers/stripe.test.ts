import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Redacted, Schema, SchemaIssue } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const wire = '{"id":"evt_stripe_1","object":"event","api_version":"2026-01-01","created":1700000000,"data":{"object":{"id":"pi_1"}},"livemode":false,"pending_webhooks":1,"request":null,"type":"payment_intent.succeeded"}';
const decodeJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Json));

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'accepts an event under its signature (independent Python hmac) and keys the delivery by event id',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_000_000);
        const receiver = yield* Receiver.make({ endpoint: Stripe, secrets: [Redacted.make('stripe-secret')] });
        const request = HttpClientRequest.post('https://hooks.test/stripe', { headers: { 'stripe-signature': 't=1700000000,v1=51b7a448bdb6aa1de49496346a4578b6809fa335ab861642854a928fc1797efa' } }).pipe(HttpClientRequest.bodyText(wire, 'application/json'));
        const { id, event } = yield* receiver.verify(HttpServerRequest.fromClientRequest(request));
        assert.strictEqual(id, 'evt_stripe_1');
        assertSome(Stripe.eventTypeOf(event), 'payment_intent.succeeded');
        assert.deepStrictEqual(event.created, DateTime.makeUnsafe('2023-11-14T22:13:20.000Z'));
    }, Effect.provide(layer)),
);

it.effect(
    'writes the creation time back in Unix seconds',
    Effect.fnUntraced(function* () {
        const event = yield* Stripe.decode(encoder.encode(wire));
        assert.deepStrictEqual(yield* decodeJson(decoder.decode(yield* Stripe.encode(event))), yield* decodeJson(wire));
    }),
);

it.effect(
    'refuses a negative count of pending webhooks',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Stripe.decode(encoder.encode(wire.replace('"pending_webhooks":1', '"pending_webhooks":-1'))));
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['pending_webhooks']],
        );
    }),
);
