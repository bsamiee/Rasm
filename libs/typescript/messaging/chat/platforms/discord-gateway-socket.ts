import { GatewayCloseCodes } from 'dfx/types';
import { Context, Deferred, Effect, Layer, Option } from 'effect';
import { Socket } from 'effect/socket';

// --- [VALUES] --------------------------------------------------------------------------

const fatalCloseCodes: readonly number[] = [GatewayCloseCodes.AuthenticationFailed, GatewayCloseCodes.InvalidShard, GatewayCloseCodes.ShardingRequired, GatewayCloseCodes.InvalidAPIVersion, GatewayCloseCodes.InvalidIntents, GatewayCloseCodes.DisallowedIntents];

// --- [TYPES] ---------------------------------------------------------------------------

class DiscordGatewaySocket extends Context.Service<DiscordGatewaySocket>()('@rasm/chat/platforms/discord-gateway-socket/DiscordGatewaySocket', {
    make: Effect.gen(function* () {
        const [open, refused] = yield* Effect.all([Socket.WebSocketConstructor, Deferred.make<number>()]);
        return {
            refusal: Deferred.await(refused),
            open: (...request: Parameters<typeof open>) => {
                const socket = open(...request);
                socket.addEventListener('close', ({ code }) => {
                    Option.fromUndefinedOr(fatalCloseCodes.find((fatal) => fatal === code)).pipe(Option.map((fatal) => Deferred.doneUnsafe(refused, Effect.succeed(fatal))));
                });
                return socket;
            },
        };
    }),
}) {
    static readonly layer = Layer.effect(
        Socket.WebSocketConstructor,
        Effect.map(this, ({ open }) => open),
    ).pipe(Layer.provideMerge(Layer.effect(this, this.make)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DiscordGatewaySocket };
