import { TeamsChat } from '@effect/chat-teams';
import { Config, type Duration, Effect, Layer, type Redacted, type Schema } from 'effect';
import type { ChatAdapter, ChatHandler } from 'effect/chat';
import type { Digest, Mac, Signature } from 'effect/crypto';
import type { HttpClient, HttpRouter } from 'effect/http';
import type { Jwk } from 'effect/jose';
import { enforceNoRedirect, layerNoRedirectFetchClient } from '#/runtime/http';

// --- [TYPES] ---------------------------------------------------------------------------

interface TeamsConfig {
    readonly appId: string;
    readonly tenantId: string;
    readonly clientSecret: Redacted.Redacted<string>;
}

interface TeamsConfigLayerOptions {
    readonly prefix?: string | undefined;
    readonly cloud?: TeamsChat.Cloud | undefined;
    readonly interactionKeys?: readonly [Redacted.Redacted<Jwk.SecretJwk>, ...Redacted.Redacted<Jwk.SecretJwk>[]] | undefined;
    readonly modalButtons?: readonly string[] | undefined;
    readonly unverified?: TeamsChat.Unverified | undefined;
}

interface TeamsWebhookOptions {
    readonly path: `/${string}`;
    readonly deadline?: Duration.Input | undefined;
    readonly interactionDeadline?: Duration.Input | undefined;
    readonly maxBodyBytes?: number | undefined;
    readonly onUnhandled?: ((activity: Schema.Json) => Effect.Effect<void>) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBJECT = 'teams';

// --- [OPERATIONS] ----------------------------------------------------------------------

const guardHttpClient = (client: HttpClient.HttpClient): HttpClient.HttpClient => enforceNoRedirect(client, SUBJECT);

const layerNoRedirectHttpClient: Layer.Layer<HttpClient.HttpClient> = layerNoRedirectFetchClient(SUBJECT);

const loadConfig = (prefix = 'TEAMS'): Config.Config<TeamsConfig> =>
    Config.all({
        appId: Config.String(`${prefix}_APP_ID`),
        tenantId: Config.String(`${prefix}_TENANT_ID`),
        clientSecret: Config.Redacted(`${prefix}_CLIENT_SECRET`),
    });

const layerFromConfig = (options: TeamsConfigLayerOptions = {}): Layer.Layer<TeamsChat.TeamsChat, Config.ConfigError, ChatAdapter.Registry | Mac.Mac | Digest.Digest> =>
    loadConfig(options.prefix).pipe(
        Effect.map(({ appId, tenantId, clientSecret }) =>
            TeamsChat.layer({
                appId,
                tenantId,
                credentials: clientSecret,
                cloud: options.cloud,
                interactionKeys: options.interactionKeys,
                modalButtons: options.modalButtons,
                unverified: options.unverified,
            }),
        ),
        Layer.unwrap,
        Layer.provide(layerNoRedirectHttpClient),
    );

const layerWebhookSafe = (options: TeamsWebhookOptions): Layer.Layer<never, never, HttpRouter.HttpRouter | TeamsChat.TeamsChat | ChatHandler.ChatHandler | Signature.Signature> => TeamsChat.layerWebhook(options).pipe(Layer.provide(layerNoRedirectHttpClient));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Teams = {
    guardHttpClient,
    layerNoRedirectHttpClient,
    loadConfig,
    layerFromConfig,
    layerWebhookSafe,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Teams, type TeamsConfig, type TeamsConfigLayerOptions, type TeamsWebhookOptions };
