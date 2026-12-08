import { TeamsChat } from '@effect/chat-teams';
import { Egress } from '@rasm/http/egress';
import { Config, Effect, Layer } from 'effect';
import { HttpClient } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerHttpClient = HttpClient.HttpClient.pipe(
    Effect.map((client) => Egress.permissive.client(client)),
    Layer.effect(HttpClient.HttpClient),
);

const loadConfig = (prefix = 'TEAMS') =>
    Config.all({
        appId: Config.String(`${prefix}_APP_ID`),
        tenantId: Config.String(`${prefix}_TENANT_ID`),
        clientSecret: Config.Redacted(`${prefix}_CLIENT_SECRET`),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Teams = {
    loadConfig,
    layerFromConfig: ({ prefix, ...rest }: Omit<Parameters<typeof TeamsChat.layer>[0], 'appId' | 'tenantId' | 'credentials'> & { readonly prefix?: string | undefined } = {}) =>
        loadConfig(prefix).pipe(
            Effect.map(({ appId, tenantId, clientSecret }) => TeamsChat.layer({ appId, tenantId, credentials: clientSecret, ...rest })),
            Layer.unwrap,
            Layer.provide(layerHttpClient),
        ),
    layerWebhookSafe: (options: Parameters<typeof TeamsChat.layerWebhook>[0]) => TeamsChat.layerWebhook(options).pipe(Layer.provide(layerHttpClient)),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Teams };
