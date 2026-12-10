import { createServer, type Socket } from 'node:net';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { SshClient } from '@rasm/ssh/client';
import { Destination } from '@rasm/ssh/destination';
import { SshError } from '@rasm/ssh/errors';
import { Array, Bytes, Deferred, Effect, ErrorReporter, Exit, Fiber, FileSystem, Option, Path, PlatformError, Queue, Schema, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ChannelSender {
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
const u64 = (value: bigint): Uint8Array => {
    const out = new Uint8Array(8);
    new DataView(out.buffer).setBigUint64(0, value);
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
    return {
        u8: () => view.getUint8(take(1)),
        u32: readU32,
        u64: () => view.getBigUint64(take(8)),
        bytes: readBytes,
        text: () => decoder.decode(readBytes()),
    };
};

const drainFrames = (current: Uint8Array, acc: readonly Uint8Array[] = []): { readonly frames: readonly Uint8Array[]; readonly rest: Uint8Array } => {
    const hasHeader = current.length >= 4;
    const length = hasHeader ? new DataView(current.buffer, current.byteOffset, current.byteLength).getUint32(0) : 0;
    return hasHeader && current.length >= 4 + length ? drainFrames(current.subarray(4 + length), [...acc, current.subarray(4, 4 + length)]) : { frames: acc, rest: current };
};

const serveMux = Effect.fnUntraced(function* (handlers: {
    readonly onOpen?: (sender: ChannelSender) => void;
    readonly onRequest?: (request: { readonly name: string; readonly command: string }, sender: ChannelSender) => void;
    readonly onData?: (chunk: Uint8Array, sender: ChannelSender) => void;
    readonly onWindowAdjust?: (bytes: number, sender: ChannelSender) => void;
}) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const folder = yield* fs.makeTempDirectoryScoped();
    const [ssh, host] = yield* Effect.all([SshClient.make(folder), Schema.decodeEffect(Destination)(baseDestination)]);
    yield* ssh.configure(host);
    const control = host.controlPath(path, folder);
    const channelDispatch: Record<number, (reader: ReturnType<typeof readerOf>, sender: ChannelSender) => void> = {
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
                const sender: ChannelSender = {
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

it.layer(layer, { excludeTestServices: true, concurrent: true })('mux and sftp protocol state machines (in-process Unix socket)', (methods) => {
    methods.effect(
        'reassembles fragmented mux/channel frames, parses exit-signal as Signaled, and rejects refused channel requests',
        Effect.fnUntraced(function* () {
            const { ssh, host } = yield* serveMux({
                onOpen: ({ sendFragmented }) => {
                    sendFragmented(channelFrame(wire.confirm, 0, u32(7), u32(65_536), u32(32_768)), 5);
                },
                onRequest: ({ command }, { sendFragmented }) => {
                    const rejected = command.includes('refuse-me');
                    const frames = rejected
                        ? [channelFrame(wire.failure, 0)]
                        : [channelFrame(wire.success, 0), channelFrame(wire.data, 0, str('frag-stdout')), channelFrame(wire.extendedData, 0, u32(1), str('frag-stderr')), channelFrame(wire.request, 0, str('exit-signal'), Uint8Array.of(0), str('INT'), Uint8Array.of(0), str(''), str('')), channelFrame(wire.eof, 0)];
                    frames.forEach((payload) => sendFragmented(payload, 3));
                },
            });
            assert.deepStrictEqual(yield* ssh.status(host), Option.some(4242));
            const session = yield* ssh.exec(host, ['ok']);
            const [stdout, stderr, exit] = yield* Effect.all([session.stdout.pipe(Stream.decodeText, Stream.mkString), session.stderr.pipe(Stream.decodeText, Stream.mkString), session.exit], { concurrency: 'unbounded' });
            const refused = yield* Effect.flip(ssh.exec(host, ['refuse-me']));
            assert.deepStrictEqual({ stdout, stderr, exit }, { stdout: 'frag-stdout', stderr: 'frag-stderr', exit: { _tag: 'Signaled', signal: 'SIGINT' } });
            assert.isTrue(Schema.is(SshError)(refused) && refused.reason._tag === 'Refused');
        }),
    );

    methods.effect(
        'blocks transmit when remote window hits zero, resumes on WindowAdjust, and fails with Protocol on window overflow',
        Effect.fnUntraced(function* () {
            const chunks = yield* Queue.unbounded<Uint8Array>();
            const senderReady = Deferred.makeUnsafe<ChannelSender>();
            const { ssh, host } = yield* serveMux({
                onOpen: (sender) => {
                    Deferred.doneUnsafe(senderReady, Exit.succeed(sender));
                    sender.send(channelFrame(wire.confirm, 0, u32(7), u32(16), u32(8)));
                },
                onRequest: (_request, { send }) => {
                    send(channelFrame(wire.success, 0));
                },
                onData: (chunk) => {
                    Queue.offerUnsafe(chunks, chunk);
                },
            });
            const session = yield* ssh.exec(host, ['window-test'], { stdin: 'pipe' });
            const payload = encoder.encode('0123456789abcdefGHIJKLMNOPQRSTUV');
            const writing = yield* Effect.forkChild(session.write(payload));
            const firstHalf = Bytes.concat([yield* Queue.take(chunks), yield* Queue.take(chunks)]);
            assert.strictEqual(decoder.decode(firstHalf), '0123456789abcdef');
            const { send } = yield* Deferred.await(senderReady);
            send(channelFrame(wire.windowAdjust, 0, u32(16)));
            const secondHalf = Bytes.concat([yield* Queue.take(chunks), yield* Queue.take(chunks)]);
            yield* Fiber.join(writing);
            assert.strictEqual(decoder.decode(Bytes.concat([firstHalf, secondHalf])), '0123456789abcdefGHIJKLMNOPQRSTUV');
            send(channelFrame(wire.windowAdjust, 0, u32(0xff_ff_ff_ff)));
            send(channelFrame(wire.windowAdjust, 0, u32(1)));
            const overflowed = yield* Effect.flip(session.exit);
            assert.isTrue(Schema.is(SshError)(overflowed) && overflowed.reason._tag === 'Protocol' && overflowed.reason.detail === 'window overflow');
        }),
    );

    methods.effect(
        'emits SSH_MSG_CHANNEL_WINDOW_ADJUST back to the peer once stdout consumption crosses half-window',
        Effect.fnUntraced(function* () {
            const adjusted = Deferred.makeUnsafe<number>();
            const chunk = new Uint8Array(64 * 1024).fill(0x61);
            const { ssh, host } = yield* serveMux({
                onOpen: ({ send }) => {
                    send(channelFrame(wire.confirm, 0, u32(7), u32(65_536), u32(32_768)));
                },
                onRequest: (_request, { send }) => {
                    send(channelFrame(wire.success, 0));
                    Array.makeBy(17, () => chunk).forEach((part) => {
                        send(channelFrame(wire.data, 0, blob(part)));
                    });
                },
                onWindowAdjust: (bytes, { send }) => {
                    Deferred.doneUnsafe(adjusted, Exit.succeed(bytes));
                    send(channelFrame(wire.request, 0, str('exit-status'), Uint8Array.of(0), u32(0)));
                    send(channelFrame(wire.eof, 0));
                },
            });
            const session = yield* ssh.exec(host, ['credit-test']);
            const [credited, totalBytes] = yield* Effect.all(
                [
                    Deferred.await(adjusted),
                    session.stdout.pipe(
                        Stream.runFold(
                            () => 0,
                            (sum, part) => sum + part.length,
                        ),
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            assert.isAtLeast(credited, 1024 * 1024);
            assert.strictEqual(totalBytes, 17 * 64 * 1024);
        }),
    );

    methods.effect(
        'negotiates SFTP v3 limits, reassembles short reads, maps SFTP status codes to PlatformError, and enforces FileSystem guards',
        Effect.fnUntraced(function* () {
            const fileContent = Uint8Array.from({ length: 2500 }, (_, index) => (index * 13 + 7) & 0xff);
            const sftpState: { buffer: Uint8Array } = { buffer: new Uint8Array() };
            const sftpHandlers: Record<number, (body: ReturnType<typeof readerOf>, sendSftp: (payload: Uint8Array) => void) => void> = {
                [wire.sftpInit]: (_body, sendSftp) => sendSftp(sftpFrame(wire.sftpVersion, u32(3), str('limits@openssh.com'), str('1'))),
                [wire.sftpExtended]: (body, sendSftp) => sendSftp(sftpFrame(wire.sftpExtendedReply, u32(body.u32()), u64(4096n), u64(64n), u64(64n), u64(16n))),
                [wire.sftpOpen]: (body, sendSftp) => sendSftp(sftpFrame(wire.sftpHandle, u32(body.u32()), str('h1'))),
                [wire.sftpFstat]: (body, sendSftp) => sendSftp(sftpFrame(wire.sftpAttrs, u32(body.u32()), u32(0x01), u64(BigInt(fileContent.length)))),
                [wire.sftpRead]: (body, sendSftp) => {
                    const id = body.u32();
                    body.text();
                    const offset = Number(body.u64());
                    const length = body.u32();
                    const part = fileContent.subarray(offset, offset + Math.min(length, 300));
                    sendSftp(part.length === 0 ? sftpFrame(wire.sftpStatus, u32(id), u32(1), str('eof'), str('')) : sftpFrame(wire.sftpData, u32(id), blob(part)));
                },
                [wire.sftpClose]: (body, sendSftp) => sendSftp(sftpFrame(wire.sftpStatus, u32(body.u32()), u32(0), str('ok'), str(''))),
                [wire.sftpStat]: (body, sendSftp) => {
                    const id = body.u32();
                    const code = Number(body.text().slice('/status/'.length));
                    sendSftp(sftpFrame(wire.sftpStatus, u32(id), u32(code), str(`code-${code}`), str('')));
                },
            };
            const { ssh, host } = yield* serveMux({
                onOpen: ({ send }) => send(channelFrame(wire.confirm, 0, u32(7), u32(256 * 1024), u32(32_768))),
                onRequest: (_request, { send }) => send(channelFrame(wire.success, 0)),
                onData: (chunk, { send }) => {
                    const drained = drainFrames(Bytes.concat([sftpState.buffer, chunk]));
                    sftpState.buffer = drained.rest;
                    drained.frames.forEach((sftpPacket) => {
                        const body = readerOf(sftpPacket);
                        sftpHandlers[body.u8()]?.(body, (payload) => send(channelFrame(wire.data, 0, blob(payload))));
                    });
                },
            });
            const sftp = yield* ssh.sftp(host);
            assert.deepStrictEqual(sftp.limits, { maxPacketLength: 32_768, maxReadLength: 1024, maxWriteLength: 1024, maxOpenHandles: 16 });
            assert.deepStrictEqual(yield* sftp.readFile('/short.bin'), fileContent);
            const remoteFs = sftp.toFileSystem();
            const statusCases = [
                { code: 2, expected: 'NotFound' },
                { code: 3, expected: 'PermissionDenied' },
                { code: 4, expected: 'Unknown' },
                { code: 5, expected: 'InvalidData' },
                { code: 9, expected: 'BadResource' },
                { code: 11, expected: 'AlreadyExists' },
                { code: 17, expected: 'Busy' },
                { code: 18, expected: 'DirectoryNotEmpty' },
            ] as const;
            const actualTags = yield* Effect.forEach(statusCases, ({ code }) =>
                remoteFs.stat(`/status/${code}`).pipe(
                    Effect.flip,
                    Effect.map((error) => error.reason._tag),
                ),
            );
            assert.deepStrictEqual(
                actualTags,
                Array.map(statusCases, ({ expected }) => expected),
            );
            const [watchErr, noFollow, negSeekErr, negTruncErr, negReadErr] = yield* Effect.all([
                remoteFs.watch('/tmp').pipe(Stream.runDrain, Effect.flip),
                remoteFs.open('/short.bin', { noFollow: true }).pipe(Effect.flip),
                remoteFs.open('/short.bin', { flag: 'r' }).pipe(
                    Effect.flatMap((file) => Effect.flip(file.seek(-1n, 'start'))),
                    Effect.scoped,
                ),
                remoteFs.open('/short.bin', { flag: 'r' }).pipe(
                    Effect.flatMap((file) => Effect.flip(file.truncate(-1))),
                    Effect.scoped,
                ),
                remoteFs.open('/short.bin', { flag: 'r' }).pipe(
                    Effect.flatMap((file) => Effect.flip(file.readAlloc(4, { position: -1n }))),
                    Effect.scoped,
                ),
            ]);
            assert.isTrue(PlatformError.isPlatformError(watchErr) && watchErr.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(noFollow) && noFollow.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(negSeekErr) && negSeekErr.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(negTruncErr) && negTruncErr.reason._tag === 'BadArgument');
            assert.isTrue(PlatformError.isPlatformError(negReadErr) && negReadErr.reason._tag === 'BadArgument');
        }),
    );

    methods('normalizes SshError reasons and reports ErrorReporter severity, ignore, and attributes', () => {
        const unreachable = SshError.of({ _tag: 'Unreachable', output: '   ' }, 'edge');
        const unreachableWithOutput = SshError.of({ _tag: 'Unreachable', output: '  conn refused \n' }, 'edge');
        const protocol = SshError.of({ _tag: 'Protocol', detail: 'bad frame' }, 'edge');
        const refused = SshError.of({ _tag: 'Refused', detail: 'denied' }, 'edge');
        const sftp = SshError.of({ _tag: 'Sftp', code: 2, detail: 'missing' }, 'edge');
        assert.deepStrictEqual(
            {
                blankOutput: unreachable.reason,
                trimmedOutput: unreachableWithOutput.reason,
                severities: [unreachable, protocol, refused, sftp].map((error) => error[ErrorReporter.severity]),
                ignored: [unreachable, protocol, refused, sftp].map((error) => error[ErrorReporter.ignore]),
                attributes: protocol[ErrorReporter.attributes],
            },
            {
                blankOutput: { _tag: 'Unreachable' },
                trimmedOutput: { _tag: 'Unreachable', output: 'conn refused' },
                severities: ['Warn', 'Warn', 'Info', 'Info'],
                ignored: [false, false, true, true],
                attributes: { detail: 'bad frame', subject: 'edge', reason: 'Protocol' },
            },
        );
    });
});
