import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Slack } from '@rasm/webhooks/providers/slack';
import { Receiver } from '@rasm/webhooks/receiver';
import { DateTime, Effect, Option, Redacted, Schema } from 'effect';
import { HttpClient, HttpClientRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { webHandlerClient } from '#/web-handler-client';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Json));

// --- [FIXTURES] ------------------------------------------------------------------------

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'answers a signed url_verification (independent Python hmac) with its challenge without dispatching',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(1_700_000_000_000);
        const receiver = yield* Receiver.make({ endpoint: Slack, secrets: [Redacted.make('slack-secret')] });
        const request = HttpClientRequest.post('https://hooks.test/slack', { headers: { 'x-slack-request-timestamp': '1700000000', 'x-slack-signature': 'v0=694351ef955b2cc2b543cade5191cf7e9dccabeaf0a219bf02b178b3fcf8823b' } }).pipe(
            HttpClientRequest.bodyText('{"type":"url_verification","token":"tok","challenge":"slack-challenge-99"}', 'application/json'),
        );
        const response = yield* request.pipe(HttpClient.execute, Effect.provide(webHandlerClient(receiver.receive(() => Effect.die('handshake reached the handler')))));
        assert.deepStrictEqual([response.status, yield* response.json], [200, { challenge: 'slack-challenge-99' }]);
    }, Effect.provide(layer)),
);

it.effect.each([
    {
        type: 'app_mention',
        id: Option.some('Ev1'),
        wire: '{"type":"event_callback","token":"tok","api_app_id":"A1","event_id":"Ev1","event_time":1700000000,"event":{"type":"app_mention","user":"U1"},"team_id":null,"enterprise_id":"E123"}',
        expected: { type: 'event_callback', token: 'tok', api_app_id: 'A1', event_id: 'Ev1', event_time: DateTime.makeUnsafe('2023-11-14T22:13:20.000Z'), event: { type: 'app_mention', user: 'U1' }, team_id: null, enterprise_id: 'E123' },
    },
    {
        type: 'app_rate_limited',
        id: Option.none(),
        wire: '{"type":"app_rate_limited","token":"tok","team_id":"T1","api_app_id":"A1","minute_rate_limited":1700000000}',
        expected: { type: 'app_rate_limited', token: 'tok', team_id: 'T1', api_app_id: 'A1', minute_rate_limited: DateTime.makeUnsafe('2023-11-14T22:13:20.000Z') },
    },
])(
    'reads $type with its delivery id and writes it back in Unix seconds',
    Effect.fnUntraced(function* ({ type, id, wire, expected }) {
        const event = yield* Slack.decode(encoder.encode(wire));
        assert.deepStrictEqual<unknown>(event, expected);
        assert.deepStrictEqual([Slack.eventTypeOf(event), Slack.deliveryIdOf(event), Slack.handshakeOf(event)], [Option.some(type), id, Option.none()]);
        assert.deepStrictEqual(yield* decodeJson(decoder.decode(yield* Slack.encode(event))), yield* decodeJson(wire));
    }),
);
