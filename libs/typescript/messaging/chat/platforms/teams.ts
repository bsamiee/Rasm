import { TeamsChat } from '@effect/chat-teams';
import { Egress } from '@rasm/http/policy/egress';
import { Config, Effect, Layer, Schema } from 'effect';
import { HttpClient } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEgress = Schema.decodeEffect(Egress);
const egressOf = ({ connectorUrl, openIdMetadataUrl, loginUrl, connectorHosts, redirectHosts, fileHostSuffixes }: TeamsChat.Cloud) =>
    decodeEgress({
        hosts: [...[connectorUrl, openIdMetadataUrl, loginUrl].map((url) => new URL(url).hostname), ...connectorHosts, ...redirectHosts, ...fileHostSuffixes.map((suffix) => suffix.replace(/^\./u, '')).flatMap((domain) => [domain, `.${domain}`])],
    });

const loadConfig = (prefix = 'teams') =>
    Config.all({
        appId: Config.String('appId'),
        tenantId: Config.String('tenantId'),
        clientSecret: Config.Redacted('clientSecret'),
    }).pipe(Config.nested(prefix));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Teams = {
    loadConfig,
    layerFromConfig: ({ prefix, ...rest }: Omit<Parameters<typeof TeamsChat.layer>[0], 'appId' | 'tenantId' | 'credentials'> & { readonly prefix?: string | undefined } = {}) =>
        Effect.all([loadConfig(prefix), egressOf(rest.cloud ?? TeamsChat.publicCloud)]).pipe(
            Effect.map(([{ appId, tenantId, clientSecret }, egress]) => TeamsChat.layer({ appId, tenantId, credentials: clientSecret, ...rest }).pipe(Layer.updateService(HttpClient.HttpClient, (client) => egress.client(client)))),
            Layer.unwrap,
        ),
    layerWebhook: (options: Parameters<typeof TeamsChat.layerWebhook>[0]) =>
        TeamsChat.TeamsChat.pipe(
            Effect.flatMap(({ cloud }) => egressOf(cloud)),
            Effect.map((egress) => TeamsChat.layerWebhook(options).pipe(Layer.updateService(HttpClient.HttpClient, (client) => egress.client(client)))),
            Layer.unwrap,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Teams };
