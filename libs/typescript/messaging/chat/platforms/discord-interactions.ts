import { DiscordChat } from '@effect/chat-discord';
import { Endpoint } from '@rasm/webhooks/endpoint';
import { Discord } from '@rasm/webhooks/providers/discord';
import { InteractionCallbackTypes, InteractionTypes } from 'dfx/types';
import { type ByteSize, type Config, Duration, Effect, Layer, Option, type Redacted, Schema } from 'effect';
import { ChatInteraction } from 'effect/chat';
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

const Interaction = Schema.StructWithRest(Schema.Struct({ type: Schema.Finite }), [Schema.JsonObject]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const answer = Effect.fnUntraced(function* (event: typeof Interaction.Type, deadline: Duration.Duration) {
    const [discord, handler] = yield* Effect.all([DiscordChat.DiscordChat, ChatInteraction.Handler]);
    const isComponent = event.type === InteractionTypes.MESSAGE_COMPONENT;
    const click: typeof handler.click = (clicked) =>
        ChatInteraction.handle(clicked, deadline).pipe(
            Effect.provideService(ChatInteraction.Handler, handler),
            Effect.map((reply) => (reply._tag === 'Late' ? ChatInteraction.ack : reply)),
        );
    const accepted = discord.interaction(event, { deadline: isComponent ? Duration.infinity : deadline }).pipe(Effect.provideService(ChatInteraction.Handler, { ...handler, click }), Effect.as(HttpServerResponse.empty({ status: 202 })));
    return yield* isComponent && Option.isNone(DiscordChat.normalizeInteraction(event)) ? Effect.succeed(HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.DEFERRED_UPDATE_MESSAGE })) : accepted;
});

const layer = ({ path, publicKey, deadline = Duration.seconds(2), tolerance, maxBodySize }: InteractionsOptions) => Endpoint.make({ ...endpoint, tolerance, maxBodySize }).layerReceiver({ path, secrets: [publicKey], handle: ({ event }) => answer(event, deadline) });

const DiscordInteractions = { layer, layerConfig: (options: Config.Config<InteractionsOptions>) => options.pipe(Effect.map(layer), Layer.unwrap) };

// --- [COMPOSITION] ---------------------------------------------------------------------

const endpoint = Endpoint.make({ scheme: Discord.scheme, payload: Interaction, handshake: ({ type }) => (type === InteractionTypes.PING ? HttpServerResponse.jsonUnsafe({ type: InteractionCallbackTypes.PONG }) : undefined) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DiscordInteractions };
