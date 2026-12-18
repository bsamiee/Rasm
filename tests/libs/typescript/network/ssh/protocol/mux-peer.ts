import { createServer, type Socket } from 'node:net';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { Array, Bytes, Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface MuxPeer {
    readonly send: (payload: Uint8Array) => void;
    readonly sendFragmented: (payload: Uint8Array, step: number) => void;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const wire = {
    hello: 0x00_00_00_01,
    version: 4,
    aliveCheck: 0x10_00_00_04,
    proxy: 0x10_00_00_0f,
    alive: 0x80_00_00_05,
    proxyOk: 0x80_00_00_0f,
    open: 90,
    confirm: 91,
    windowAdjust: 93,
    data: 94,
    extendedData: 95,
    eof: 96,
    request: 98,
    success: 99,
    failure: 100,
    sftpInit: 1,
    sftpVersion: 2,
    sftpOpen: 3,
    sftpClose: 4,
    sftpRead: 5,
    sftpFstat: 8,
    sftpStat: 17,
    sftpStatus: 101,
    sftpHandle: 102,
    sftpData: 103,
    sftpAttrs: 105,
    sftpExtended: 200,
    sftpExtendedReply: 201,
} as const;
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const baseDestination = {
    name: 'mockmux',
    host: '127.0.0.1',
    port: 22,
    user: 'tester',
    identity: { _tag: 'Agent', socket: '/run/agent.sock' },
    trust: { _tag: 'HostKeys', keys: ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'] },
    route: { _tag: 'Direct', preferred: [] },
    persist: 30_000,
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const u32 = (value: number): Uint8Array => {
    const out = new Uint8Array(4);
    new DataView(out.buffer).setUint32(0, value);
    return out;
};
const blob = (data: Uint8Array): Uint8Array => Bytes.concat([u32(data.length), data]);
const str = (value: string): Uint8Array => blob(encoder.encode(value));
const frame = (parts: readonly Uint8Array[]): Uint8Array => blob(Bytes.concat(parts));
const channelFrame = (type: number, recipient: number, ...parts: readonly Uint8Array[]): Uint8Array => frame([Uint8Array.of(0, type), u32(recipient), ...parts]);
const sftpFrame = (type: number, ...parts: readonly Uint8Array[]): Uint8Array => frame([Uint8Array.of(type), ...parts]);

const readerOf = (data: Uint8Array) => {
    const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
    const position = { current: 0 };
    const take = (size: number) => {
        const start = position.current;
        position.current = start + size;
        return start;
    };
    const readU32 = () => view.getUint32(take(4));
    const readBytes = () => {
        const length = readU32();
        const start = take(length);
        return data.subarray(start, start + length);
    };
    return { u8: () => view.getUint8(take(1)), u32: readU32, u64: () => view.getBigUint64(take(8)), bytes: readBytes, text: () => decoder.decode(readBytes()) };
};

const drainFrames = (current: Uint8Array, acc: readonly Uint8Array[] = []): { readonly frames: readonly Uint8Array[]; readonly rest: Uint8Array } => {
    const hasHeader = current.length >= 4;
    const length = hasHeader ? new DataView(current.buffer, current.byteOffset, current.byteLength).getUint32(0) : 0;
    return hasHeader && current.length >= 4 + length ? drainFrames(current.subarray(4 + length), [...acc, current.subarray(4, 4 + length)]) : { frames: acc, rest: current };
};

const serve = Effect.fnUntraced(function* (handlers: {
    readonly onOpen?: (sender: MuxPeer) => void;
    readonly onRequest?: (request: { readonly name: string; readonly command: string }, sender: MuxPeer) => void;
    readonly onData?: (chunk: Uint8Array, sender: MuxPeer) => void;
    readonly onWindowAdjust?: (bytes: number, sender: MuxPeer) => void;
}) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)(baseDestination)]);
    yield* ssh.configure(host);
    const control = host.controlPath(path, folder);
    const channelDispatch: Record<number, (reader: ReturnType<typeof readerOf>, sender: MuxPeer) => void> = {
        [wire.open]: (_reader, sender) => handlers.onOpen?.(sender),
        [wire.request]: (reader, sender) => {
            reader.u32();
            const name = reader.text();
            reader.u8();
            handlers.onRequest?.({ name, command: name === 'exec' ? reader.text() : '' }, sender);
        },
        [wire.data]: (reader, sender) => {
            reader.u32();
            handlers.onData?.(reader.bytes(), sender);
        },
        [wire.windowAdjust]: (reader, sender) => {
            reader.u32();
            handlers.onWindowAdjust?.(reader.u32(), sender);
        },
    };
    yield* Effect.acquireRelease(
        Effect.callback<ReturnType<typeof createServer>>((resume) => {
            const server = createServer((socket: Socket) => {
                const state: { buffer: Uint8Array; mode: 'hello' | 'mux' | 'proxy' } = { buffer: new Uint8Array(), mode: 'hello' };
                const sender: MuxPeer = {
                    send: (payload) => {
                        socket.write(payload);
                    },
                    sendFragmented: (payload, step) => {
                        Array.unfold(0, (offset) => (offset < payload.length ? Option.some([payload.subarray(offset, offset + step), offset + step] as const) : Option.none())).forEach((slice) => {
                            socket.write(slice);
                        });
                    },
                };
                const modeDispatch: Record<typeof state.mode, (packet: Uint8Array) => void> = {
                    hello: () => {
                        state.mode = 'mux';
                        sender.sendFragmented(frame([u32(wire.hello), u32(wire.version)]), 3);
                    },
                    mux: (packet) => {
                        const reader = readerOf(packet);
                        const code = reader.u32();
                        const id = reader.u32();
                        const muxDispatch: Record<number, () => void> = {
                            [wire.aliveCheck]: () => sender.send(frame([u32(wire.alive), u32(id), u32(4242)])),
                            [wire.proxy]: () => {
                                state.mode = 'proxy';
                                sender.sendFragmented(frame([u32(wire.proxyOk), u32(id)]), 2);
                            },
                        };
                        muxDispatch[code]?.();
                    },
                    proxy: (packet) => {
                        const reader = readerOf(packet);
                        reader.u8();
                        channelDispatch[reader.u8()]?.(reader, sender);
                    },
                };
                socket.on('data', (chunk: Uint8Array) => {
                    const drained = drainFrames(Bytes.concat([state.buffer, chunk]));
                    state.buffer = drained.rest;
                    drained.frames.forEach((packet) => modeDispatch[state.mode](packet));
                });
            });
            server.listen(control, () => resume(Effect.succeed(server)));
        }),
        (server) =>
            Effect.callback<void>((resume) => {
                server.close(() => resume(Effect.void));
            }),
    );
    return { ssh, host };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const MuxPeer = {
    wire,
    encoder,
    decoder,
    u32,
    u64: (value: bigint): Uint8Array => {
        const out = new Uint8Array(8);
        new DataView(out.buffer).setBigUint64(0, value);
        return out;
    },
    blob,
    str,
    frame,
    channelFrame,
    sftpFrame,
    readerOf,
    drainFrames,
    serve,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MuxPeer };
