import { TeamsChat } from '@effect/chat-teams';
import { Config, Effect, Layer } from 'effect';
import type { HttpClient } from 'effect/http';
import { ChatHttp } from '#/runtime/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'teams';

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerNoRedirectHttpClient = ChatHttp.layerNoRedirect(SUBJECT);

const loadConfig = (prefix = 'TEAMS') =>
    Config.all({
        appId: Config.String(`${prefix}_APP_ID`),
        tenantId: Config.String(`${prefix}_TENANT_ID`),
        clientSecret: Config.Redacted(`${prefix}_CLIENT_SECRET`),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Teams = {
    guardHttpClient: (client: HttpClient.HttpClient) => ChatHttp.noRedirect(client, SUBJECT),
    layerNoRedirectHttpClient,
    loadConfig,
    layerFromConfig: ({ prefix, ...rest }: Omit<Parameters<typeof TeamsChat.layer>[0], 'appId' | 'tenantId' | 'credentials'> & { readonly prefix?: string | undefined } = {}) =>
        loadConfig(prefix).pipe(
            Effect.map(({ appId, tenantId, clientSecret }) => TeamsChat.layer({ appId, tenantId, credentials: clientSecret, ...rest })),
            Layer.unwrap,
            Layer.provide(layerNoRedirectHttpClient),
        ),
    layerWebhookSafe: (options: Parameters<typeof TeamsChat.layerWebhook>[0]) => TeamsChat.layerWebhook(options).pipe(Layer.provide(layerNoRedirectHttpClient)),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Teams };
