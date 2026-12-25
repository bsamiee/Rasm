import { DiscordChat } from '@effect/chat-discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Discord } from '@rasm/webhooks/providers/discord';
import { InteractionCallbackTypes, InteractionTypes } from 'dfx/types';
import { type ByteSize, type Config, type Duration, Effect, Layer, type Redacted, Schema } from 'effect';
import type { Signature } from 'effect/crypto';
import { type HttpRouter, HttpServerResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

interface InteractionsOptions {
    readonly path: HttpRouter.PathInput;
    readonly publicKey: Redacted.Redacted<string> | Signature.PublicKey<Signature.Ed25519>;
    readonly deadline?: Duration.Duration | undefined;
    readonly tolerance?: Duration.Duration | undefined;
    readonly maxBodySize?: ByteSize.Input | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const layer = ({ path, publicKey, deadline, tolerance, maxBodySize }: InteractionsOptions) =>
    Endpoint.make({ ...endpoint, tolerance, maxBodySize }).layerReceiver({ path, secrets: [publicKey], handle: ({ event }) => DiscordChat.DiscordChat.use((discord) => discord.interaction(event, { deadline })).pipe(Effect.as(HttpServerResponse.empty({ status: 202 }))) });

const DiscordInteractions = { layer, layerConfig: (options: Config.Config<InteractionsOptions>) => options.pipe(Effect.map(layer), Layer.unwrap) };

// --- [COMPOSITION] ---------------------------------------------------------------------

const endpoint = Endpoint.make({ scheme: Discord.scheme, payload: Schema.StructWithRest(Schema.Struct({ type: Schema.Finite }), [Schema.JsonObject]), handshake: ({ type }) => (type === InteractionTypes.PING ? HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.PONG }) : undefined) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DiscordInteractions };
