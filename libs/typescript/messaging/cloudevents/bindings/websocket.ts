import { Array, Channel, Effect, Function, Option, Stream, String } from 'effect';
import { Socket } from 'effect/socket';
import type { CloudEventError } from '#/errors';
import type { EventFormat } from '#/format';
import { JsonFormat } from '#/formats/json';
import { ProtobufFormat } from '#/formats/protobuf';

// --- [CONSTANTS] -----------------------------------------------------------------------

const structuredFormats: readonly EventFormat[] = [JsonFormat.event, ProtobufFormat.event];
const protocols = structuredFormats.flatMap((format) => Option.toArray(format.subprotocol));

// --- [OPERATIONS] ----------------------------------------------------------------------

const WebSocketBinding = {
    negotiate: (offered: string | readonly string[], supported: readonly EventFormat[] = structuredFormats): Option.Option<EventFormat> =>
        Array.findFirst(Array.ensure(offered).flatMap(String.split(',')).map(String.trim), (candidate) => Array.findFirst(supported, (format) => Option.contains(format.subprotocol, candidate))),
    make: (url: string | Effect.Effect<string>, options?: Parameters<typeof Socket.makeWebSocket>[1]) => Socket.makeWebSocket(url, { protocols, ...options }),
    layer: (url: string | Effect.Effect<string>, options?: Parameters<typeof Socket.layerWebSocket>[1]) => Socket.layerWebSocket(url, { protocols, ...options }),

    stream: <A>(format: EventFormat<A>, socket: Socket.Socket): Stream.Stream<A, Socket.SocketError | CloudEventError> => Stream.mapEffect(Socket.toStream(socket), Function.flow(format.decode, Effect.fromResult)),
    channel: <A, W extends string | Uint8Array, IE = never>(format: EventFormat<A, W>, socket: Socket.Socket): Channel.Channel<Array.NonEmptyReadonlyArray<A>, Socket.SocketError | CloudEventError | IE, void, Array.NonEmptyReadonlyArray<A | Socket.CloseEvent>, IE> =>
        Channel.identity<Array.NonEmptyReadonlyArray<A | Socket.CloseEvent>, IE, unknown>().pipe(
            Channel.mapEffect((chunk) => Effect.forEach(chunk, (item): Effect.Effect<W | Socket.CloseEvent, CloudEventError> => (Socket.isCloseEvent(item) ? Effect.succeed(item) : Effect.fromResult(format.encode(item))))),
            Channel.pipeTo(Socket.toChannel<CloudEventError | IE>(socket)),
            Channel.mapEffect(Effect.forEach(Function.flow(format.decode, Effect.fromResult))),
        ),
    send: <A>(format: EventFormat<A>, socket: Socket.Socket, values: Array.NonEmptyReadonlyArray<A>) =>
        Effect.forEach(values, Function.flow(format.encode, Effect.fromResult)).pipe(
            Effect.zipWith(socket.writer, (frames, writer) => writer.writeAll(frames)),
            Effect.flatten,
            Effect.scoped,
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebSocketBinding };
