import { TeamsChat } from '@effect/chat-teams';
import { Egress } from '@rasm/http/policy/egress';
import { Config, Effect, Layer, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const egressOf = ({ connectorUrl, openIdMetadataUrl, loginUrl, connectorHosts, redirectHosts, fileHostSuffixes }: TeamsChat.Cloud) =>
    Schema.decodeEffect(Egress)({
        hosts: [...[connectorUrl, openIdMetadataUrl, loginUrl].map((url) => new URL(url).hostname), ...connectorHosts, ...redirectHosts, ...fileHostSuffixes.map((suffix) => suffix.replace(/^\./u, '')).flatMap((domain) => [domain, `.${domain}`])],
    }).pipe(
        Effect.map((egress) => egress.layer()),
        Layer.unwrap,
    );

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
        loadConfig(prefix).pipe(
            Effect.map(({ appId, tenantId, clientSecret }) => TeamsChat.layer({ appId, tenantId, credentials: clientSecret, ...rest })),
            Layer.unwrap,
            Layer.provide(egressOf(rest.cloud ?? TeamsChat.publicCloud)),
        ),
    layerWebhook: (options: Parameters<typeof TeamsChat.layerWebhook>[0]) =>
        TeamsChat.TeamsChat.pipe(
            Effect.map(({ cloud }) => TeamsChat.layerWebhook(options).pipe(Layer.provide(egressOf(cloud)))),
            Layer.unwrap,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Teams };
