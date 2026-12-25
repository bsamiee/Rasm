import { GatewayCloseCodes } from 'dfx/types';
import { Deferred, Effect, Layer, Option } from 'effect';
import { ChatError } from 'effect/chat';
import { Socket } from 'effect/socket';

// --- [VALUES] --------------------------------------------------------------------------

const refusals = new Map<number | undefined, typeof ChatError.Unauthenticated | typeof ChatError.InvalidRequest | typeof ChatError.Forbidden>([
    [GatewayCloseCodes.AuthenticationFailed, ChatError.Unauthenticated],
    [GatewayCloseCodes.InvalidShard, ChatError.InvalidRequest],
    [GatewayCloseCodes.ShardingRequired, ChatError.InvalidRequest],
    [GatewayCloseCodes.InvalidAPIVersion, ChatError.InvalidRequest],
    [GatewayCloseCodes.InvalidIntents, ChatError.InvalidRequest],
    [GatewayCloseCodes.DisallowedIntents, ChatError.Forbidden],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const discordLaunch = Effect.fn('discordLaunch')(function* <A, E, R>(gateway: Layer.Layer<A, E, R>) {
    const [open, refused] = yield* Effect.all([Socket.WebSocketConstructor, Deferred.make<never, ChatError.ChatError>()]);
    const watched = Layer.succeed(Socket.WebSocketConstructor, (...request) => {
        const socket = open(...request);
        socket.addEventListener('close', ({ code }) => {
            Option.map(Option.fromUndefinedOr(refusals.get(code)), (Reason) => Deferred.doneUnsafe(refused, Effect.fail(new ChatError.ChatError({ platform: 'discord', op: 'gateway', reason: new Reason({ detail: `gateway_${code}` }) }))));
        });
        return socket;
    });
    return yield* gateway.pipe(Layer.provide(watched), Layer.launch, Effect.raceFirst(Deferred.await(refused)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { discordLaunch };
