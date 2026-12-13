import { createServer, type Server, type Socket } from 'node:net';
import { Array, Bytes, Effect, Function, Option, Order, pipe } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Pending = { readonly parts: readonly Uint8Array[]; readonly size: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUX = { hello: 0x00_00_00_01, version: 4, aliveCheck: 0x10_00_00_04, alive: 0x80_00_00_05, proxy: 0x10_00_00_0f, proxied: 0x80_00_00_0f, pid: 4242 } as const;
const CHANNEL = { open: 90, confirm: 91, windowAdjust: 93, data: 94, request: 98, success: 99, local: 7, window: 2 * 1024 * 1024, packet: 32 * 1024 } as const;
const SFTP = { init: 1, version: 2, open: 3, close: 4, read: 5, write: 6, fstat: 8, status: 101, handle: 102, data: 103, attrs: 105, extended: 200, extendedReply: 201, truncate: 0x10, size: 0x01 } as const;
const LIMITS = [262_144n, 261_120n, 261_120n, 64n] as const;
const EMPTY: Pending = { parts: [], size: 0 };
const encoder = new TextEncoder();
const decoder = new TextDecoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const u32 = (value: number) => Uint8Array.of(value >>> 24, (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff);
const u64 = (value: bigint) => Uint8Array.from({ length: 8 }, (_, index) => Number((value >> BigInt(56 - index * 8)) & 0xffn));
const blob = (data: Uint8Array) => Bytes.concat([u32(data.length), data]);
const frame = (...parts: readonly Uint8Array[]) => blob(Bytes.concat(parts));
const text = (value: string) => blob(encoder.encode(value));
const status = (id: number, code: number) => frame(Uint8Array.of(SFTP.status), u32(id), u32(code), text(code === 0 ? 'ok' : 'eof'), text(''));

const reader = (data: Uint8Array) => {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const cursor = { at: 0 };
    const take = (size: number) => {
        const start = cursor.at;
        cursor.at = start + size;
        return start;
    };
    const bytes = () => {
        const length = view.getUint32(take(4));
        const start = take(length);
        return data.subarray(start, start + length);
    };
    const fields = { u8: () => view.getUint8(take(1)), u32: () => view.getUint32(take(4)), u64: () => view.getBigUint64(take(8)), bytes, text: () => decoder.decode(bytes()) };
    return { ...fields, skip: (size: number) => pipe(take(size), Function.constant(fields)) };
};

const split = (pending: Pending, found: readonly Uint8Array[] = []): readonly [Pending, readonly Uint8Array[]] => {
    const need =
        pending.size < 4
            ? Number.POSITIVE_INFINITY
            : 4 +
              Array.head(pending.parts)
                  .pipe(
                      Option.filter((first) => first.length >= 4),
                      Option.getOrElse(() => Bytes.concat(pending.parts)),
                      reader,
                  )
                  .u32();
    return pending.size < need ? [pending, found] : pipe(Bytes.concat(pending.parts), (whole) => split({ parts: [whole.subarray(need)], size: pending.size - need }, [...found, whole.subarray(4, need)]));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ControlMaster = {
    serve: (control: string, files: ReadonlyMap<string, Uint8Array>) => {
        const uploads = new Map<string, Map<bigint, Uint8Array>>();
        const sockets = new Set<Socket>();
        const answers: Record<number, (request: ReturnType<typeof reader>) => Uint8Array> = {
            [SFTP.init]: () => frame(Uint8Array.of(SFTP.version), u32(3), text('limits@openssh.com'), text('1')),
            [SFTP.extended]: (request) => frame(Uint8Array.of(SFTP.extendedReply), u32(request.u32()), ...LIMITS.map(u64)),
            [SFTP.open]: (request) => {
                const id = request.u32();
                const path = request.text();
                const flags = request.u32();
                uploads.set(path, (flags & SFTP.truncate) === 0 ? (uploads.get(path) ?? new Map<bigint, Uint8Array>()) : new Map());
                return frame(Uint8Array.of(SFTP.handle), u32(id), text(path));
            },
            [SFTP.fstat]: (request) => {
                const id = request.u32();
                const handle = request.text();
                return frame(Uint8Array.of(SFTP.attrs), u32(id), u32(SFTP.size), u64(BigInt(files.get(handle)?.length ?? 0)));
            },
            [SFTP.read]: (request) => {
                const id = request.u32();
                const handle = request.text();
                const offset = Number(request.u64());
                const length = request.u32();
                const part = (files.get(handle) ?? new Uint8Array()).subarray(offset, offset + length);
                return part.length === 0 ? status(id, 1) : frame(Uint8Array.of(SFTP.data), u32(id), blob(part));
            },
            [SFTP.write]: (request) => {
                const id = request.u32();
                const handle = request.text();
                const offset = request.u64();
                const data = request.bytes();
                uploads.get(handle)?.set(offset, data);
                return status(id, 0);
            },
            [SFTP.close]: (request) => status(request.u32(), 0),
        };
        return Effect.acquireRelease(
            Effect.callback<Server>((resume) => {
                const server = createServer((socket: Socket) => {
                    const state: { mode: 'hello' | 'mux' | 'proxy'; socket: Pending; sftp: Pending } = { mode: 'hello', socket: EMPTY, sftp: EMPTY };
                    const send = (...parts: readonly Uint8Array[]) => {
                        socket.write(frame(...parts));
                    };
                    const channel = (type: number, ...parts: readonly Uint8Array[]) => send(Uint8Array.of(0, type), u32(0), ...parts);
                    const controls: Record<number, (id: number) => void> = {
                        [MUX.aliveCheck]: (id) => send(u32(MUX.alive), u32(id), u32(MUX.pid)),
                        [MUX.proxy]: (id) => {
                            state.mode = 'proxy';
                            send(u32(MUX.proxied), u32(id));
                        },
                    };
                    const channels: Record<number, (message: ReturnType<typeof reader>) => void> = {
                        [CHANNEL.open]: () => channel(CHANNEL.confirm, u32(CHANNEL.local), u32(CHANNEL.window), u32(CHANNEL.packet)),
                        [CHANNEL.request]: () => channel(CHANNEL.success),
                        [CHANNEL.data]: (message) => {
                            const chunk = message.skip(4).bytes();
                            channel(CHANNEL.windowAdjust, u32(chunk.length));
                            const [rest, packets] = split({ parts: [...state.sftp.parts, chunk], size: state.sftp.size + chunk.length });
                            state.sftp = rest;
                            packets
                                .flatMap((packet) => pipe(reader(packet), (request) => Array.fromNullishOr(answers[request.u8()]?.(request))))
                                .forEach((payload) => {
                                    Array.makeBy(Math.ceil(payload.length / CHANNEL.packet), (index) => payload.subarray(index * CHANNEL.packet, (index + 1) * CHANNEL.packet)).forEach((part) => channel(CHANNEL.data, blob(part)));
                                });
                        },
                    };
                    const modes = {
                        hello: () => {
                            state.mode = 'mux';
                            send(u32(MUX.hello), u32(MUX.version));
                        },
                        mux: (packet: Uint8Array) => pipe(reader(packet), (request) => controls[request.u32()]?.(request.u32())),
                        proxy: (packet: Uint8Array) => pipe(reader(packet), (message) => channels[message.skip(1).u8()]?.(message)),
                    };
                    sockets.add(socket);
                    socket.on('error', Function.constVoid);
                    socket.on('data', (chunk: Uint8Array) => {
                        const [rest, packets] = split({ parts: [...state.socket.parts, chunk], size: state.socket.size + chunk.length });
                        state.socket = rest;
                        packets.forEach((packet) => modes[state.mode](packet));
                    });
                });
                server.listen(control, () => resume(Effect.succeed(server)));
            }),
            (server) =>
                Effect.callback<void>((resume) => {
                    server.close(() => resume(Effect.void));
                    sockets.forEach((socket) => {
                        socket.destroy();
                    });
                }),
        ).pipe(
            Effect.as({
                uploaded: (path: string) => Bytes.concat(Array.fromIterable(uploads.get(path) ?? []).sort(([left], [right]) => Order.BigInt(left, right)).map(([, bytes]) => bytes)),
            }),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ControlMaster };
