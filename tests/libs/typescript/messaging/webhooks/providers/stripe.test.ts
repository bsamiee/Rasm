import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Stripe } from '@rasm/webhooks/providers/stripe';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Redacted, Schema, SchemaIssue } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.JsonObject);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJson = Schema.decodeEffect(Json);

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const wire = '{"id":"evt_stripe_1","object":"event","api_version":"2026-01-01","created":1700000000,"data":{"object":{"id":"pi_1"}},"livemode":false,"pending_webhooks":1,"request":null,"type":"payment_intent.succeeded"}';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'verifies the signed Stripe wire fixture, keys it by event id, and writes Unix seconds',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_000_000);
        const receiver = yield* Receiver.make({ endpoint: Stripe, secrets: [Redacted.make('stripe-secret')] });
        const request = HttpClientRequest.post('https://hooks.test/stripe', { headers: { 'stripe-signature': 't=1700000000,v1=51b7a448bdb6aa1de49496346a4578b6809fa335ab861642854a928fc1797efa' } }).pipe(HttpClientRequest.bodyText(wire, Stripe.contentType));
        const { id, event } = yield* receiver.verify(HttpServerRequest.fromClientRequest(request));
        assert.strictEqual(id, 'evt_stripe_1');
        assertSome(Stripe.eventTypeOf(event), 'payment_intent.succeeded');
        assert.deepStrictEqual(event.created, DateTime.makeUnsafe('2023-11-14T22:13:20.000Z'));
        assert.deepStrictEqual(yield* decodeJson(decoder.decode(yield* Stripe.encode(event))), yield* decodeJson(wire));
    }, Effect.provide(layer)),
);

it.effect(
    'refuses a negative count of pending webhooks',
    Effect.fnUntraced(function* () {
        const payload = { ...(yield* decodeJson(wire)), pending_webhooks: -1 };
        const failure = yield* Effect.flip(Stripe.decode(encoder.encode(yield* Schema.encodeEffect(Json)(payload))));
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['pending_webhooks']],
        );
    }),
);
