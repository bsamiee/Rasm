import { Array, Channel, Data, Effect, Option, Predicate, Result, Stream, String, Struct } from 'effect';
import { Headers, HttpServerRequest } from 'effect/http';
import { Socket } from 'effect/socket';
import { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';
import type { EventFormat } from '#/format';
import { JsonFormat } from '#/formats/json';

// --- [TYPES] ---------------------------------------------------------------------------

class WebSocketBinding extends Data.Class<{ readonly socket: Socket.Socket; readonly format?: EventFormat | undefined }> {
    // --- [HANDSHAKE]

    static readonly connect = (url: string | Effect.Effect<string>, { format = JsonFormat, ...options }: { readonly format?: EventFormat | undefined } & Omit<NonNullable<Parameters<typeof Socket.makeWebSocket>[1]>, 'protocols'> = {}) =>
        Effect.map(Socket.makeWebSocket(url, { ...options, protocols: format.subprotocol }), (socket) => new WebSocketBinding({ socket, format }));

    static readonly negotiate = (subprotocols: string | Iterable<string>, formats: readonly EventFormat[] = [JsonFormat]): Result.Result<EventFormat, CloudEventError> => {
        const names = (Predicate.isString(subprotocols) ? [subprotocols] : Array.fromIterable(subprotocols)).flatMap(String.split(',')).map(String.trim);
        return Array.findFirst(names, (name) => Array.findFirst(formats, ({ subprotocol }) => subprotocol === name)).pipe(
            Result.fromOption(() => CloudEventError.of({ _tag: 'UnsupportedMediaType', received: Option.liftPredicate(names.join(), String.isNonEmpty), expected: formats.map(Struct.get('subprotocol')) }, 'sec-websocket-protocol')),
        );
    };

    static readonly accept = Effect.fnUntraced(function* (formats?: readonly EventFormat[]) {
        const request = yield* HttpServerRequest.HttpServerRequest;
        const [selectedSubprotocol = ''] = Option.getOrElse(Headers.get(request.headers, 'sec-websocket-protocol'), () => '').split(',');
        const format = yield* Effect.fromResult(WebSocketBinding.negotiate(selectedSubprotocol, formats));
        return new WebSocketBinding({ socket: yield* request.upgrade, format });
    });

    // --- [EVENTS]

    readonly #format = this.format ?? JsonFormat;
    readonly #encode = (event: CloudEvent) => this.#format.encode(event).pipe(Result.map(Struct.get('body')), Effect.fromResult);
    readonly #decode = (frame: Uint8Array) => Effect.fromResult(this.#format.decode(frame));

    events(): Stream.Stream<CloudEvent, Socket.SocketError | CloudEventError> {
        return Stream.mapEffect(Socket.toStream(this.socket), this.#decode);
    }

    channel<IE = never>(): Channel.Channel<Array.NonEmptyReadonlyArray<CloudEvent>, Socket.SocketError | CloudEventError | IE, void, Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE> {
        return Channel.identity<Array.NonEmptyReadonlyArray<CloudEvent | Socket.CloseEvent>, IE, unknown>().pipe(
            Channel.mapEffect(Effect.forEach((item): Effect.Effect<string | Uint8Array | Socket.CloseEvent, CloudEventError> => (Socket.isCloseEvent(item) ? Effect.succeed(item) : this.#encode(item)))),
            Channel.pipeTo(Socket.toChannel<CloudEventError | IE>(this.socket)),
            Channel.mapEffect(Effect.forEach(this.#decode)),
        );
    }

    send(events: Array.NonEmptyReadonlyArray<CloudEvent>): Effect.Effect<void, Socket.SocketError | CloudEventError> {
        return Effect.forEach(events, this.#encode).pipe(
            Effect.zipWith(this.socket.writer, (frames, writer) => writer.writeAll(frames)),
            Effect.flatten,
            Effect.scoped,
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebSocketBinding };
