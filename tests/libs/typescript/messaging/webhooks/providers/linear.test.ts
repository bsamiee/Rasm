import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertSome } from '@effect/vitest/utils';
import { HttpSecurityError } from '@rasm/http/errors';
import { Linear } from '@rasm/webhooks/providers/linear';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Redacted, Schema } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeWire = Schema.encodeEffect(Schema.fromJsonString(Schema.Json));

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const envelope = { organizationId: 'org-1', webhookId: 'wh-1', createdAt: '2023-11-14T22:13:20.000Z', webhookTimestamp: 1_700_000_001_000 };

const receiving = Receiver.make({ endpoint: Linear, secrets: [Redacted.make('linear-secret')] });
const signed = HttpClientRequest.post('https://hooks.test/linear', { headers: { 'linear-signature': '66a183c2cf74856fe538b13ccdf2010114cc050ea59c6079c2f148ef4c8c506d' } }).pipe(
    HttpClientRequest.bodyText('{"type":"Issue","action":"create","data":{"id":"iss-1"},"actor":null,"updatedFrom":null,"url":null,"organizationId":"org-1","webhookId":"wh-1","createdAt":"2023-11-14T22:13:20.000Z","webhookTimestamp":1700000000000}', 'application/json'),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { type: 'Issue', action: 'create', data: { id: 'iss-1' }, actor: null, updatedFrom: null, url: null },
    { type: 'IssueSLA', action: 'breach', issueData: { id: 'iss-2' }, url: null },
    { type: 'PermissionChange', action: 'update', appUserId: 'u-1', oauthClientId: 'c-1', addedTeamIds: ['t-1'], removedTeamIds: ['old-team'], canAccessAllPublicTeams: false },
] as const)(
    'reads a $type payload with the fields of its type and names it $type.$action',
    Effect.fnUntraced(function* (fields) {
        const wire = { ...envelope, ...fields };
        const event = yield* Linear.decode(encoder.encode(yield* encodeWire(wire)));
        assert.deepStrictEqual(event, { ...wire, createdAt: DateTime.makeUnsafe(1_700_000_000_000), webhookTimestamp: DateTime.makeUnsafe(1_700_000_001_000) });
        assertSome(Linear.eventTypeOf(event), `${fields.type}.${fields.action}`);
    }),
);

it.effect.each([1_699_999_940_000, 1_700_000_060_000])(
    'accepts a signed delivery stamped 1 minute away from %d (independent Python hmac)',
    Effect.fnUntraced(function* (now) {
        yield* TestClock.setTime(now);
        const { event } = yield* (yield* receiving).verify(HttpServerRequest.fromClientRequest(signed));
        assertSome(Linear.eventTypeOf(event), 'Issue.create');
    }, Effect.provide(layer)),
);

it.effect.each([1_699_999_939_000, 1_700_000_061_000])(
    'refuses a signed delivery stamped 61 seconds away from %d as stale',
    Effect.fnUntraced(function* (now) {
        yield* TestClock.setTime(now);
        const failure = yield* Effect.flip((yield* receiving).verify(HttpServerRequest.fromClientRequest(signed)));
        assertInstanceOf(failure, HttpSecurityError);
        assert.strictEqual(failure.reason._tag, 'Stale');
    }, Effect.provide(layer)),
);
