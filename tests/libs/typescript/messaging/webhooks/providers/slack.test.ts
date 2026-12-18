import { layer } from '@effect/platform-node/NodeCrypto';
import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/policy/egress';
import { Slack } from '@rasm/webhooks/providers/slack';
import { Receiver } from '@rasm/webhooks/receiver';
import { Sender } from '@rasm/webhooks/sender';
import { DateTime, Effect, Option, Redacted } from 'effect';
import { HttpClientRequest, HttpServerRequest } from 'effect/http';
import { TestClock } from 'effect/testing';
import { Fixture } from '#/signed-request';
import { DeliveryFixture } from '#/typed-delivery';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { url } = DeliveryFixture;
const providerSecret = Redacted.make('provider-secret');
const now = 1_700_000_000_000;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'answers Slack URL verification without dispatching an event',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [slackSender, slackReceiver] = yield* Effect.all([Sender.make({ endpoint: Slack, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Slack, secrets: [providerSecret] })]);
        const slackHandler = yield* slackReceiver.toWebHandler(() => Effect.die('handshake must bypass handler'));
        const slackReq = yield* slackSender.buildRequest(url, { event: { type: 'url_verification', token: 'tok', challenge: 'slack-challenge-99' } });
        const slackRes = yield* HttpClientRequest.toWeb(slackReq).pipe(Effect.flatMap((request) => Effect.promise(() => slackHandler(request))));
        assert.strictEqual(slackRes.status, 200);
        assert.deepStrictEqual(yield* Effect.promise(() => slackRes.json()), { challenge: 'slack-challenge-99' });
    }, Effect.provide(layer)),
);

it.effect(
    'uses Slack event id and nested event type for callbacks',
    Effect.fnUntraced(function* () {
        yield* TestClock.setTime(now);
        const [slackSender, slackReceiver] = yield* Effect.all([Sender.make({ endpoint: Slack, secrets: [providerSecret], egress: Egress.permissive }), Receiver.make({ endpoint: Slack, secrets: [providerSecret] })]);
        const slackCallbackBytes = yield* Slack.encode({ type: 'event_callback', token: 'tok', api_app_id: 'A1', event_id: 'Ev1', event_time: DateTime.makeUnsafe(now), event: { type: 'app_mention', user: 'U1' }, team_id: null, enterprise_id: 'E123' });
        const slackRateLimitedBytes = yield* Slack.encode({ type: 'app_rate_limited', token: 'tok', team_id: 'T1', api_app_id: 'A1', minute_rate_limited: DateTime.makeUnsafe(now) });
        const [callbackSigned, rateLimitedSigned] = yield* Effect.all([slackSender.sign(Fixture.post(slackCallbackBytes, url), 'ignored'), slackSender.sign(Fixture.post(slackRateLimitedBytes, url), 'ignored')]);
        const [slackCallback, slackRateLimited] = yield* Effect.all([slackReceiver.verify(HttpServerRequest.fromClientRequest(callbackSigned)), slackReceiver.verify(HttpServerRequest.fromClientRequest(rateLimitedSigned))]);
        assert.deepStrictEqual([slackCallback.id, Slack.eventTypeOf(slackCallback.event), Slack.handshakeOf(slackCallback.event), Slack.eventTypeOf(slackRateLimited.event)], ['Ev1', Option.some('app_mention'), Option.none(), Option.some('app_rate_limited')]);
    }, Effect.provide(layer)),
);
