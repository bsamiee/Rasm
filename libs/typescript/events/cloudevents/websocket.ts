import { Array, Channel, Effect, Function, Option, Stream, String } from 'effect';
import { Socket } from 'effect/socket';
import type { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [CONSTANTS] -----------------------------------------------------------------------

const formats: Array.NonEmptyReadonlyArray<EventFormat> = [EventFormat.json, EventFormat.protobuf];
const protocols = formats.flatMap((format) => Option.toArray(format.subprotocol));

// --- [COMPOSITION] ---------------------------------------------------------------------

const WebSocketBinding = {
    negotiate: (offered: string | readonly string[], supported: readonly EventFormat[] = formats): Option.Option<EventFormat> => Array.findFirst(Array.ensure(offered).flatMap(String.split(',')).map(String.trim), (candidate) => Array.findFirst(supported, (format) => Option.contains(format.subprotocol, candidate))),
    makeWebSocket: (url: string | Effect.Effect<string>, options?: Parameters<typeof Socket.makeWebSocket>[1]) => Socket.makeWebSocket(url, { protocols, ...options }),
    layerWebSocket: (url: string | Effect.Effect<string>, options?: Parameters<typeof Socket.layerWebSocket>[1]) => Socket.layerWebSocket(url, { protocols, ...options }),
    toStream: (socket: Socket.Socket, format: EventFormat = EventFormat.json): Stream.Stream<CloudEvent, Socket.SocketError | CloudEventError> => Stream.mapEffect(Socket.toStream(socket), Function.flow(format.decode, Effect.fromResult)),
    toChannel: <IE = never>(socket: Socket.Socket, format: EventFormat = EventFormat.json): Channel.Channel<Array.NonEmptyReadonlyArray<CloudEvent>, Socket.SocketError | CloudEventError | IE, void, Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE> =>
        Channel.identity<Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE, unknown>().pipe(
            Channel.mapEffect((chunk) => Effect.forEach(chunk, (item): Effect.Effect<string | Uint8Array | Socket.CloseEvent, CloudEventError> => (Socket.isCloseEvent(item) ? Effect.succeed(item) : Effect.fromResult(format.encode(item))))),
            Channel.pipeTo(Socket.toChannel<CloudEventError | IE>(socket)),
            Channel.mapEffect(Effect.forEach(Function.flow(format.decode, Effect.fromResult))),
        ),
    send: Effect.fnUntraced(function* (socket: Socket.Socket, events: Array.NonEmptyReadonlyArray<CloudEvent>, format: EventFormat = EventFormat.json) {
        const frames = yield* Effect.forEach(events, Function.flow(format.encode, Effect.fromResult));
        const writer = yield* socket.writer;
        yield* writer.writeAll(frames);
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebSocketBinding };
