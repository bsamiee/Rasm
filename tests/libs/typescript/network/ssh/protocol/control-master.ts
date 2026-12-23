import { make } from '@effect/platform-node/NodeSocketServer';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { Array, Bytes, Effect, FileSystem, Match, Option, Path, Predicate, Record, Ref, Schema, Stream } from 'effect';
import { Socket } from 'effect/socket';

// --- [VALUES] --------------------------------------------------------------------------

const mux = { hello: 0x00_00_00_01, version: 4, aliveCheck: 0x10_00_00_04, proxy: 0x10_00_00_0f, alive: 0x80_00_00_05, proxyOk: 0x80_00_00_0f, pid: 4242 } as const;
const channel = { open: 90, confirm: 91, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, request: 98, success: 99, failure: 100 } as const;
const sftp = { init: 1, version: 2, open: 3, close: 4, read: 5, fstat: 8, stat: 17, status: 101, handle: 102, data: 103, attrs: 105, extended: 200, extendedReply: 201 } as const;
const whole = Number.MAX_SAFE_INTEGER;
const destination = { name: 'master', host: '127.0.0.1', user: 'tester', identity: { _tag: 'Agent', socket: '/run/agent.sock' }, trust: { _tag: 'HostKeys', keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | string | Uint8Array | boolean;
type Reader = ReturnType<typeof read>;
type Sender = ReturnType<typeof sender>;
type Handler<A> = (value: A, send: Sender) => Effect.Effect<void, Socket.SocketError>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

const word = (value: number) => Uint8Array.from([24, 16, 8, 0], (shift) => (value >>> shift) & 0xff);
const encode: (field: Field) => Uint8Array = Match.type<Field>().pipe(
    Match.when(Predicate.isNumber, word),
    Match.when(Predicate.isBigInt, (value) => Bytes.concat([word(Number(value >> 32n)), word(Number(value & 0xff_ff_ff_ffn))])),
    Match.when(Predicate.isBoolean, (flag) => Uint8Array.of(flag ? 1 : 0)),
    Match.when(Predicate.isString, (text) => encode(new TextEncoder().encode(text))),
    Match.orElse((bytes) => Bytes.concat([word(bytes.length), bytes])),
);
const frame = (parts: readonly Uint8Array[]) => encode(Bytes.concat(parts));

// --- [DECODING]

const frames = (data: Uint8Array, found: readonly Uint8Array[] = []): { readonly rest: Uint8Array; readonly found: readonly Uint8Array[] } => {
    const length = data.length >= 4 ? new DataView(data.buffer, data.byteOffset).getUint32(0) : whole;
    return data.length >= 4 + length ? frames(data.subarray(4 + length), [...found, data.subarray(4, 4 + length)]) : { rest: data, found };
};
const read = (data: Uint8Array) => {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const cursor = { offset: 0 };
    const take = (size: number) => {
        const start = cursor.offset;
        cursor.offset = start + size;
        return start;
    };
    const bytes = () => {
        const size = view.getUint32(take(4));
        const start = take(size);
        return data.subarray(start, start + size);
    };
    return { u8: () => view.getUint8(take(1)), u32: () => view.getUint32(take(4)), u64: () => view.getBigUint64(take(8)), bytes, text: () => new TextDecoder().decode(bytes()) };
};

// --- [SERVING]

const sender = (write: (chunk: Uint8Array) => Effect.Effect<void, Socket.SocketError>) => {
    const send = (payload: Uint8Array, step: number) =>
        Effect.forEach(
            Array.makeBy(Math.ceil(payload.length / step), (index) => payload.subarray(index * step, (index + 1) * step)),
            write,
            { discard: true },
        );
    return {
        mux: (fields: readonly Field[], step = whole) => send(frame(fields.map(encode)), step),
        channel: (type: keyof typeof channel, fields: readonly Field[], step = whole) => send(frame([Uint8Array.of(0, channel[type]), ...fields.map(encode)]), step),
        sftp: (type: keyof typeof sftp, fields: readonly Field[]) => send(frame([Uint8Array.of(0, channel.data), word(0), encode(frame([Uint8Array.of(sftp[type]), ...fields.map(encode)]))]), whole),
    };
};
const controlMaster = Effect.fnUntraced(function* (
    handlers: { readonly open?: (send: Sender) => Effect.Effect<void, Socket.SocketError>; readonly request?: Handler<{ readonly name: string; readonly command: string }>; readonly data?: Handler<Uint8Array>; readonly windowAdjust?: Handler<number>; readonly sftp?: Partial<Record<keyof typeof sftp, Handler<Reader>>> },
    at?: string,
) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)(destination)]);
    yield* ssh.configure(host);
    const server = yield* make({ path: at ?? host.controlPath(path, folder) });
    yield* server
        .run(
            Effect.fnUntraced(
                function* (socket: Socket.Socket) {
                    const send = sender((yield* socket.writer).write);
                    const pending = yield* Ref.make<Uint8Array>(new Uint8Array());
                    const messages: Record<number, (message: Reader) => Effect.Effect<void, Socket.SocketError>> = {
                        [channel.open]: () => handlers.open?.(send) ?? Effect.void,
                        [channel.request]: (message) => {
                            message.u32();
                            const name = message.text();
                            message.u8();
                            return handlers.request?.({ name, command: name === 'exec' ? message.text() : '' }, send) ?? Effect.void;
                        },
                        [channel.data]: (message) => {
                            message.u32();
                            const chunk = message.bytes();
                            return handlers.sftp === undefined
                                ? (handlers.data?.(chunk, send) ?? Effect.void)
                                : pending.pipe(
                                      Ref.modify((rest) => {
                                          const split = frames(Bytes.concat([rest, chunk]));
                                          return [split.found, split.rest] as const;
                                      }),
                                      Effect.flatMap(
                                          Effect.forEach(
                                              (packet) =>
                                                  Array.findFirst(Record.toEntries(sftp), ([, code]) => code === packet[0]).pipe(
                                                      Option.flatMap(([name]) => Option.fromNullishOr(handlers.sftp?.[name])),
                                                      Option.match({ onNone: () => Effect.void, onSome: (handle) => handle(read(packet.subarray(1)), send) }),
                                                  ),
                                              { discard: true },
                                          ),
                                      ),
                                  );
                        },
                        [channel.windowAdjust]: (message) => {
                            message.u32();
                            return handlers.windowAdjust?.(message.u32(), send) ?? Effect.void;
                        },
                    };
                    const modes = {
                        hello: () => Effect.as(send.mux([mux.hello, mux.version], 3), 'mux' as const),
                        mux: (packet: Uint8Array) => {
                            const message = read(packet);
                            const code = message.u32();
                            const id = message.u32();
                            return code === mux.proxy ? Effect.as(send.mux([mux.proxyOk, id], 2), 'proxy' as const) : Effect.as(code === mux.aliveCheck ? send.mux([mux.alive, id, mux.pid]) : Effect.void, 'mux' as const);
                        },
                        proxy: (packet: Uint8Array) => {
                            const message = read(packet);
                            message.u8();
                            return Effect.as(messages[message.u8()]?.(message) ?? Effect.void, 'proxy' as const);
                        },
                    };
                    yield* Socket.toStream(socket).pipe(
                        Stream.mapAccum(
                            (): Uint8Array => new Uint8Array(),
                            (rest, chunk) => {
                                const split = frames(Bytes.concat([rest, chunk]));
                                return [split.rest, split.found] as const;
                            },
                        ),
                        Stream.runFoldEffect(
                            (): keyof typeof modes => 'hello',
                            (mode, packet) => modes[mode](packet),
                        ),
                    );
                },
                Effect.scoped,
                Effect.ignore(),
            ),
        )
        .pipe(Effect.forkScoped);
    return { ssh, host };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { controlMaster };
