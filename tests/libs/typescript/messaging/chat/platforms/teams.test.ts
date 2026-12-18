import { TeamsChat } from '@effect/chat-teams';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Teams } from '@rasm/chat/platforms/teams';
import { Array, ConfigProvider, Effect, Layer, Ref } from 'effect';
import { Chat, ChatError } from 'effect/chat';
import { Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));
const cloud = {
    connectorUrl: 'https://connector.contoso.example/teams',
    connectorHosts: ['regional.contoso.example'],
    openIdMetadataUrl: 'https://identity.contoso.example/openid',
    issuer: 'https://identity.contoso.example',
    loginUrl: 'https://login.contoso.example',
    connectorScope: 'https://connector.contoso.example/.default',
    fileHostSuffixes: ['.files.contoso.example'],
    redirectHosts: ['media.contoso.example'],
};
const config = ConfigProvider.layer(ConfigProvider.fromUnknown({ customTeams: { appId: 'app-id', tenantId: 'tenant-id', clientSecret: 'teams-secret' } }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'derives Teams Connector and token-service egress from the configured cloud and prefix',
    Effect.fnUntraced(function* () {
        const requests = yield* Ref.make<readonly { readonly method: string; readonly url: string }[]>([]);
        const http = HttpClient.make((request) => Ref.update(requests, Array.append({ method: request.method, url: request.url })).pipe(Effect.as(HttpClientResponse.fromWeb(request, Response.json(request.url.includes('/oauth2/') ? { access_token: 'teams-token', expires_in: 3600 } : { id: 'document' })))));
        const teamsLayer = Teams.layerFromConfig({ prefix: 'customTeams', cloud }).pipe(Layer.provide(Layer.mergeAll(Chat.layer, crypto, Layer.succeed(HttpClient.HttpClient, http), config)));
        const result = yield* TeamsChat.TeamsChat.use((teams) => Effect.all([teams.call('GET', '/v3/conversations/one'), teams.call('GET', '/v3/conversations/two', undefined, { serviceUrl: 'https://regional.contoso.example/teams' })], { concurrency: 1 })).pipe(Effect.provide(teamsLayer));
        assert.deepStrictEqual(result, [{ id: 'document' }, { id: 'document' }]);
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { method: 'POST', url: 'https://login.contoso.example/tenant-id/oauth2/v2.0/token' },
            { method: 'GET', url: 'https://connector.contoso.example/teams/v3/conversations/one' },
            { method: 'GET', url: 'https://regional.contoso.example/teams/v3/conversations/two' },
        ]);
    }),
);

it.effect.each([
    { label: 'plain HTTP token endpoint', loginUrl: 'http://login.contoso.example' },
    { label: 'loopback token endpoint', loginUrl: 'https://127.0.0.1' },
])(
    'refuses a Teams $label through the derived egress policy before reaching transport',
    Effect.fnUntraced(function* ({ loginUrl }) {
        const http = HttpClient.make(() => Effect.die('blocked Teams egress reached transport'));
        const teamsLayer = Teams.layerFromConfig({ prefix: 'customTeams', cloud: { ...cloud, loginUrl } }).pipe(Layer.provide(Layer.mergeAll(Chat.layer, crypto, Layer.succeed(HttpClient.HttpClient, http), config)));
        const error = yield* TeamsChat.TeamsChat.use((teams) => teams.call('GET', '/v3/conversations/one')).pipe(Chat.withoutRetries, Effect.provide(teamsLayer), Effect.flip);
        assertInstanceOf(error, ChatError.ChatError);
        assertInstanceOf(error.reason, ChatError.Transport);
        assert.strictEqual(error.reason.detail, 'InvalidUrlError');
    }),
);
