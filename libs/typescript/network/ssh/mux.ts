import { makeNet } from '@effect/platform-node/NodeSocket';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { type Array, Boolean, Bytes, Cause, Data, Deferred, Duration, Effect, Exit, Function, Match, Option, Predicate, Queue, Record, Redacted, Ref, Result, Scope, Semaphore, Sink, Stream, TxRef } from 'effect';
import { Host as Address, type NetAddress } from 'effect/net';
import { type ChildProcess, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import { Forward } from '#/forward';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | boolean | string | Uint8Array | { readonly raw: Uint8Array };
type PtyOptions = Readonly<{
    term?: string | undefined;
    cols?: number | undefined;
    rows?: number | undefined;
    widthPx?: number | undefined;
    heightPx?: number | undefined;
    modes?: Uint8Array | undefined;
}>;
type SessionOptions<E = never, R = never> = Readonly<{
    env?: ChildProcess.CommandOptions['env'];
    stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R> | undefined;
    pty?: PtyOptions | undefined;
    timeout?: Duration.Input | undefined;
}>;
type ExecOptions<E = never, R = never> = SessionOptions<E, R> &
    Readonly<{
        format?: CommandLine.Format | undefined;
        closeSignal?: boolean | undefined;
    }>;
type SessionHandle<E = never> = Readonly<{
    stdout: Stream.Stream<Uint8Array, SshError>;
    stderr: Stream.Stream<Uint8Array, SshError>;
    stdin: Sink.Sink<void, Uint8Array, never, SshError>;
    write: (bytes: Uint8Array) => Effect.Effect<void, SshError>;
    eof: Effect.Effect<void, SshError>;
    resize: (cols: number, rows: number, widthPx?: number, heightPx?: number) => Effect.Effect<void, SshError>;
    signal: (name: string) => Effect.Effect<void, SshError>;
    exit: Effect.Effect<number, SshError | E>;
}>;
type ChannelState = Readonly<{
    windowDelta: number;
    eofSent: boolean;
    closeSent: boolean;
    remoteClosed: boolean;
    discardReplies: number;
}>;
type MuxReply = Data.TaggedEnum<{
    Ok: object;
    Refused: { readonly detail: string };
    Alive: { readonly pid: number };
    RemotePort: { readonly port: number };
    ExtInfo: { readonly message: string };
    Proxy: object;
    Closed: object;
}>;
type ChannelMessage = Data.TaggedEnum<{
    OpenConfirmation: { readonly remote: number; readonly window: number; readonly packet: number };
    OpenFailure: { readonly detail: string };
    WindowAdjust: { readonly bytes: number };
    Data: { readonly bytes: Uint8Array };
    ExtendedData: { readonly dataType: number; readonly bytes: Uint8Array };
    Eof: object;
    Close: object;
    ExitStatus: { readonly code: number };
    ExitSignal: { readonly signal: string };
    Request: { readonly reply: boolean };
    Reply: { readonly ok: boolean };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const maxUint32 = 0xff_ff_ff_ff;
const mux = {
    version: 4,
    id: 0,
    maxFrame: 256 * 1024,
    streamlocal: 0xff_ff_ff_fe,
    forward: { Local: 1, Remote: 2, Dynamic: 3 },
    request: { hello: 0x00_00_00_01, alive: 0x10_00_00_04, terminate: 0x10_00_00_05, open: 0x10_00_00_06, close: 0x10_00_00_07, stop: 0x10_00_00_09, proxy: 0x10_00_00_0f, info: 0x20_00_00_01 },
    reply: { ok: 0x80_00_00_01, denied: 0x80_00_00_02, failure: 0x80_00_00_03, alive: 0x80_00_00_05, remotePort: 0x80_00_00_07, proxy: 0x80_00_00_0f, extInfo: 0x90_00_00_01 },
} as const;
const ssh = {
    window: 64 * 32 * 1024,
    packet: 32 * 1024,
    stderrType: 1,
    origin: ['127.0.0.1', 65_535],
    message: { open: 90, confirm: 91, fail: 92, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, close: 97, request: 98, success: 99, failure: 100 },
    defaultPty: { term: 'xterm-256color', cols: 80, rows: 24, widthPx: 0, heightPx: 0, modes: Uint8Array.of(0) },
} as const;
const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const MuxReply = Data.taggedEnum<MuxReply>();
const ChannelMessage = Data.taggedEnum<ChannelMessage>();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WIRE]

const packFrame = (prefix: readonly number[], fields: readonly Field[]): Uint8Array => {
    const writer = new SshWriter();
    writer.writeUint32(0);
    for (const byte of prefix) {
        writer.writeUint8(byte);
    }
    for (const field of fields) {
        if (Predicate.isNumber(field)) {
            writer.writeUint32(field);
        } else if (Predicate.isBigInt(field)) {
            writer.writeUint64(field);
        } else if (Predicate.isBoolean(field)) {
            writer.writeUint8(field ? 1 : 0);
        } else if (Predicate.isString(field)) {
            writer.writeString(field);
        } else if (field instanceof Uint8Array) {
            writer.writeUint32(field.length);
            writer.writeBytes(field);
        } else {
            writer.writeBytes(field.raw);
        }
    }
    const end = writer.getOffset();
    writer.seek(0);
    writer.writeUint32(end - 4);
    writer.seek(end);
    return writer.toUint8Array();
};
const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());
const gather = Effect.fnUntraced(function* <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, need: number, initial: Uint8Array) {
    const chunks: Uint8Array[] = initial.length === 0 ? [] : [initial];
    let total = initial.length;
    while (total < need) {
        const incoming = yield* pull;
        for (const chunk of incoming) {
            chunks.push(chunk);
            total += chunk.length;
        }
    }
    return chunks.length === 1 && chunks[0] !== undefined ? chunks[0] : Bytes.concat(chunks);
});
const readFrame = (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, subject: string) =>
    Effect.fnUntraced(function* (buffer: Uint8Array) {
        const header = yield* gather(pull, 4, buffer);
        const length = new SshReader(header).readUint32();
        if (length > mux.maxFrame) {
            return yield* SshError.of({ _tag: 'Protocol', detail: `frame length ${length}` }, subject)();
        }
        const packet = yield* gather(pull, 4 + length, header);
        return [packet.subarray(4, 4 + length), packet.subarray(4 + length)] as const;
    });

// --- [CONTROL]

const encodeEndpoint = (endpoint: Address.HostPort | NetAddress.UnixPathAddress) =>
    Match.valueTags(endpoint, {
        HostPort: ({ host, port }) => [Address.formatHost(host), port] as const,
        UnixPathAddress: ({ path }) => [path, mux.streamlocal] as const,
    });
const encodeForward = (forward: Forward) => [mux.forward[forward._tag], ...encodeEndpoint(forward.bind), ...Forward.matchOrElse(forward, { Dynamic: () => ['socks', 0] as const }, ({ connect }) => encodeEndpoint(connect))] as const;
const parseRefusal = (reader: SshReader) => MuxReply.Refused({ detail: reader.readString() });
const muxReplies = new Map<number, (reader: SshReader) => MuxReply>([
    [mux.reply.ok, () => MuxReply.Ok()],
    [mux.reply.denied, parseRefusal],
    [mux.reply.failure, parseRefusal],
    [mux.reply.alive, (reader) => MuxReply.Alive({ pid: reader.readUint32() })],
    [mux.reply.remotePort, (reader) => MuxReply.RemotePort({ port: reader.readUint32() })],
    [mux.reply.proxy, () => MuxReply.Proxy()],
    [
        mux.reply.extInfo,
        (reader) => {
            const status = reader.readUint32();
            const message = reader.readString();
            return status === 1 ? MuxReply.ExtInfo({ message }) : MuxReply.Refused({ detail: message });
        },
    ],
]);
const verifyHello = (frame: Uint8Array) =>
    Result.flatMap(
        Result.try({
            try: () => {
                const reader = new SshReader(frame);
                return [reader.readUint32(), reader.readUint32()] as const;
            },
            catch: () => `hello length ${frame.length}`,
        }),
        ([type, version]) => (type === mux.request.hello && version === mux.version ? Result.void : Result.fail(`hello 0x${type.toString(16).padStart(8, '0')} version ${version}`)),
    );
const decodeReply = ([frame, rest]: readonly [Uint8Array, Uint8Array]) =>
    Result.gen(function* () {
        const reader = new SshReader(frame);
        const [type, id] = yield* Result.try({
            try: () => [reader.readUint32(), reader.readUint32()] as const,
            catch: () => `reply length ${frame.length}`,
        });
        const code = `reply 0x${type.toString(16).padStart(8, '0')}`;
        const parser = yield* Result.fromNullishOr(muxReplies.get(type), () => code);
        yield* id === mux.id ? Result.void : Result.fail(`${code} id ${id}`);
        const parsed = yield* Result.try({
            try: () => {
                const value = parser(reader);
                if (reader.remaining() !== 0) {
                    throw new Error(`trailing ${reader.remaining()}`);
                }
                return value;
            },
            catch: () => `${code} length ${frame.length}`,
        });
        yield* parsed._tag === 'Proxy' || rest.length === 0 ? Result.void : Result.fail(`${code} trailing ${rest.length}`);
        return [parsed, rest] as const;
    });
const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>) {
    const scope = Scope.forkUnsafe(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const makeScopedReader = Effect.fnUntraced(function* (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, initial: Uint8Array) {
    const abort = Deferred.makeUnsafe<never, Socket.SocketError>();
    const leftover = Ref.makeUnsafe(initial);
    yield* Effect.addFinalizer(() => Deferred.fail(abort, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) })));
    const readNext = Effect.gen(function* () {
        const pending = yield* Ref.getAndSet(leftover, new Uint8Array());
        if (pending.length > 0) {
            return [pending] as const;
        }
        return yield* Effect.raceFirst(Deferred.await(abort), pull);
    });
    return {
        pull: readNext,
        upgrade: Socket.SocketUpgradeError.unsupported,
    };
});
const connect = Effect.fnUntraced(
    function* (control: string, subject: string, _timeout: Duration.Input, type: number, ...body: readonly (number | string)[]) {
        const protocol = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, subject)();
        yield* Effect.annotateCurrentSpan({ [ATTR_SERVER_ADDRESS]: subject, [ATTR_NETWORK_TRANSPORT]: 'unix' });
        const raw = yield* makeNet({ path: control });
        const pull = yield* Socket.readerBytes(raw);
        const writer = yield* raw.writer;
        const nextFrame = readFrame(pull, subject);
        yield* writer.write(packFrame([], [mux.request.hello, mux.version]));
        const [hello, buffer] = yield* nextFrame(new Uint8Array());
        yield* verifyHello(hello).pipe(Result.mapError(protocol), Effect.fromResult);
        yield* writer.write(packFrame([], [type, mux.id, ...body]));
        const [reply, rest] = yield* nextFrame(buffer).pipe(
            Effect.flatMap((packet) => decodeReply(packet).pipe(Result.mapError(protocol), Effect.fromResult)),
            Effect.catchReason('SocketError', 'SocketCloseError', () => Effect.succeed([MuxReply.Closed(), new Uint8Array()] as const)),
        );
        const socket = Socket.make({ reader: makeScopedReader(pull, rest), writer: raw.writer });
        return { reply, rest, socket, pull, writer };
    },
    (effect, _control, subject, timeout) => effect.pipe(Effect.timeout(timeout), Effect.catchTag(['SocketError', 'TimeoutError'], SshError.of({ _tag: 'Unreachable' }, subject))),
);
const reject = (subject: string, reply: MuxReply): SshError =>
    Match.value(reply).pipe(
        Match.tag('Refused', ({ detail }) => SshError.of({ _tag: 'Refused', detail }, subject)()),
        Match.tag('Closed', () => SshError.of({ _tag: 'Unreachable' }, subject)()),
        Match.orElse(({ _tag }) => SshError.of({ _tag: 'Protocol', detail: `reply ${_tag}` }, subject)()),
    );
const expectOk = (subject: string) => (reply: MuxReply) => (reply._tag === 'Ok' ? Effect.void : reject(subject, reply));
const controlCall = <A>(control: string, subject: string, timeout: Duration.Input, type: number, body: readonly (number | string)[], decode: (reply: MuxReply) => Effect.Effect<A, SshError>) => Effect.scoped(Effect.flatMap(connect(control, subject, timeout, type, ...body), ({ reply }) => decode(reply)));

// --- [CHANNEL]

const normalizeSignal = (name: string) => {
    const [base = ''] = name.split('@');
    const upper = base.toUpperCase();
    return upper.startsWith('SIG') ? upper.slice(3) : upper;
};
const parseChannelRequest = (reader: SshReader): ChannelMessage => {
    const name = reader.readString();
    const wantReply = reader.readUint8() !== 0;
    return Match.value(name).pipe(
        Match.when('exit-status', () => ChannelMessage.ExitStatus({ code: reader.readUint32() })),
        Match.when('exit-signal', () => {
            const signal = reader.readString();
            reader.readUint8();
            reader.readString();
            reader.readString();
            return ChannelMessage.ExitSignal({ signal });
        }),
        Match.orElse(() => ChannelMessage.Request({ reply: wantReply })),
    );
};
const channelMessages = new Map<number, (reader: SshReader) => ChannelMessage>([
    [
        ssh.message.confirm,
        (reader) => {
            const remote = reader.readUint32();
            const window = reader.readUint32();
            const packet = reader.readUint32();
            if (packet === 0) {
                throw new Error('zero max packet size');
            }
            return ChannelMessage.OpenConfirmation({ remote, window, packet });
        },
    ],
    [
        ssh.message.fail,
        (reader) => {
            const code = reader.readUint32();
            const description = reader.readString();
            reader.readString();
            return ChannelMessage.OpenFailure({ detail: `${code} ${description}`.trim() });
        },
    ],
    [ssh.message.windowAdjust, (reader) => ChannelMessage.WindowAdjust({ bytes: reader.readUint32() })],
    [ssh.message.data, (reader) => ChannelMessage.Data({ bytes: readLengthBytes(reader) })],
    [
        ssh.message.extendedData,
        (reader) => {
            const dataType = reader.readUint32();
            return ChannelMessage.ExtendedData({ dataType, bytes: readLengthBytes(reader) });
        },
    ],
    [ssh.message.eof, () => ChannelMessage.Eof()],
    [ssh.message.close, () => ChannelMessage.Close()],
    [ssh.message.request, parseChannelRequest],
    [ssh.message.success, () => ChannelMessage.Reply({ ok: true })],
    [ssh.message.failure, () => ChannelMessage.Reply({ ok: false })],
]);
const decodeChannel = (frame: Uint8Array, subject: string) =>
    Effect.fromResult(
        Result.try({
            try: () => {
                const reader = new SshReader(frame);
                const pad = reader.readUint8();
                if (pad !== 0) {
                    throw new Error(`pad ${pad}`);
                }
                const type = reader.readUint8();
                const parser = channelMessages.get(type);
                if (parser === undefined) {
                    throw new Error(`unknown message ${type}`);
                }
                const recipient = reader.readUint32();
                if (recipient !== 0) {
                    throw new Error(`recipient ${recipient}`);
                }
                const parsed = parser(reader);
                if (parsed._tag !== 'Request' && reader.remaining() !== 0) {
                    throw new Error(`trailing ${reader.remaining()}`);
                }
                return parsed;
            },
            catch: SshError.of({ _tag: 'Protocol', detail: `message ${frame.subarray(0, 2).join(' ')} length ${frame.length}` }, subject),
        }),
    );
const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk);
const writeSocketError = (cause: SshError) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
const withTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, subject: string, timeout: Duration.Input) => effect.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, subject)));
const openChannel = Effect.fnUntraced(function* (control: string, subject: string, kind: string, fields: readonly Field[], options?: { readonly ignoreExtended?: boolean | undefined }) {
    const unreachable = SshError.of({ _tag: 'Unreachable' }, subject);
    const { reply, rest, pull, writer } = yield* connect(control, subject, Duration.infinity, mux.request.proxy);
    if (reply._tag !== 'Proxy') {
        return yield* reject(subject, reply);
    }
    const confirmOpen = Deferred.makeUnsafe<{ readonly remote: number; readonly packet: number }, SshError>();
    const status = Deferred.makeUnsafe<number, SshError>();
    const windowBytes = TxRef.makeUnsafe<Result.Result<number, SshError>>(Result.succeed(0));
    const state = Ref.makeUnsafe<ChannelState>({ windowDelta: 0, eofSent: false, closeSent: false, remoteClosed: false, discardReplies: 0 });
    const requestLock = Semaphore.makeUnsafe(1);
    const writeLock = Semaphore.makeUnsafe(1);
    const frameLock = Semaphore.makeUnsafe(1);
    const [replies, data, extended] = yield* Effect.all([Queue.unbounded<boolean, SshError>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>()]);
    const send = (type: number, ...body: readonly Field[]) => Effect.mapError(writer.write(packFrame([0, type], body)), unreachable);
    const sendChannel = (type: number, ...body: readonly Field[]) =>
        Ref.get(state).pipe(
            Effect.flatMap(({ closeSent }) => (closeSent ? SshError.of({ _tag: 'Protocol', detail: 'channel closed' }, subject)() : send(type, ...body))),
            frameLock.withPermits(1),
        );
    const failChannel = (error: SshError) => Effect.all([Deferred.fail(confirmOpen, error), Queue.fail(replies, error), Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), TxRef.set(windowBytes, Result.fail(error))], { discard: true });
    const closeOutputs = Effect.all([Ref.update(state, (current) => ({ ...current, remoteClosed: true })), Queue.end(data), Queue.end(extended)], { discard: true });
    const sendCloseFor = (remote: number) =>
        Ref.modify(state, (current) => (current.closeSent ? [false, current] : [true, { ...current, closeSent: true }])).pipe(
            Effect.flatMap((shouldSend) => (shouldSend ? Effect.ignore(send(ssh.message.close, remote)) : Effect.void)),
            frameLock.withPermits(1),
        );
    const requireOpen = Effect.gen(function* () {
        const opened = yield* Deferred.poll(confirmOpen);
        return yield* Option.match(opened, {
            onNone: () => SshError.of({ _tag: 'Protocol', detail: 'message before open' }, subject)(),
            onSome: Function.identity,
        });
    });
    const creditBytes = Effect.fnUntraced(function* (remote: number, length: number) {
        const due = yield* Ref.modify(state, (current) => {
            if (current.remoteClosed) {
                return [0, current];
            }
            const next = current.windowDelta + length;
            return next >= ssh.window / 2 ? [next, { ...current, windowDelta: 0 }] : [0, { ...current, windowDelta: next }];
        });
        if (due > 0) {
            yield* Effect.ignore(sendChannel(ssh.message.windowAdjust, remote, due));
        }
    });
    const dispatch = ChannelMessage.$match({
        OpenConfirmation: Effect.fnUntraced(function* ({ remote, window, packet }) {
            if (Deferred.isDoneUnsafe(confirmOpen)) {
                return yield* SshError.of({ _tag: 'Protocol', detail: 'duplicate open confirmation' }, subject)();
            }
            yield* TxRef.set(windowBytes, Result.succeed(window));
            yield* Deferred.succeed(confirmOpen, { remote, packet });
        }),
        OpenFailure: Effect.fnUntraced(function* ({ detail }) {
            const error = SshError.of({ _tag: 'Refused', detail }, subject)();
            if (!(yield* Deferred.fail(confirmOpen, error))) {
                yield* failChannel(SshError.of({ _tag: 'Protocol', detail: `unexpected open failure: ${detail}` }, subject)());
            }
        }),
        WindowAdjust: Effect.fnUntraced(function* ({ bytes }) {
            yield* requireOpen;
            const overflowed = yield* TxRef.modify(windowBytes, (current) => {
                if (Result.isFailure(current)) {
                    return [false, current] as const;
                }
                const next = current.success + bytes;
                return next > maxUint32 ? ([true, current] as const) : ([false, Result.succeed(next)] as const);
            });
            if (overflowed) {
                return yield* SshError.of({ _tag: 'Protocol', detail: 'window overflow' }, subject)();
            }
        }),
        Data: Effect.fnUntraced(function* ({ bytes }) {
            yield* requireOpen;
            yield* Queue.offer(data, bytes);
        }),
        ExtendedData: Effect.fnUntraced(function* ({ dataType, bytes }) {
            const { remote } = yield* requireOpen;
            yield* options?.ignoreExtended !== true && dataType === ssh.stderrType ? Queue.offer(extended, bytes) : creditBytes(remote, bytes.length);
        }),
        Eof: Effect.fnUntraced(function* () {
            yield* requireOpen;
            yield* closeOutputs;
        }),
        Close: Effect.fnUntraced(function* () {
            const opened = yield* Deferred.poll(confirmOpen);
            yield* closeOutputs;
            const outcome = Option.isSome(opened) ? yield* Effect.exit(opened.value) : undefined;
            if (outcome !== undefined && Exit.isSuccess(outcome)) {
                yield* sendCloseFor(outcome.value.remote);
            }
            yield* failChannel(SshError.of({ _tag: 'Protocol', detail: 'close' }, subject)());
        }),
        ExitStatus: Effect.fnUntraced(function* ({ code }) {
            yield* requireOpen;
            yield* Deferred.succeed(status, code);
        }),
        ExitSignal: Effect.fnUntraced(function* ({ signal }) {
            yield* requireOpen;
            yield* Deferred.fail(status, SshError.of({ _tag: 'Signal', signal }, subject)());
        }),
        Request: Effect.fnUntraced(function* ({ reply: wantReply }) {
            if (!wantReply) {
                return;
            }
            const { remote } = yield* requireOpen;
            yield* Effect.ignore(sendChannel(ssh.message.failure, remote));
        }),
        Reply: Effect.fnUntraced(function* ({ ok }) {
            yield* requireOpen;
            const dropped = yield* Ref.modify(state, (current) => (current.discardReplies > 0 ? [true, { ...current, discardReplies: current.discardReplies - 1 }] : [false, current]));
            if (!dropped) {
                yield* Queue.offer(replies, ok);
            }
        }),
    });
    yield* Stream.unfold(rest, readFrame(pull, subject)).pipe(
        Stream.mapEffect((frame) => decodeChannel(frame, subject)),
        Stream.takeUntil(Predicate.or(ChannelMessage.$is('Close'), ChannelMessage.$is('OpenFailure'))),
        Stream.runForEach(dispatch),
        Effect.catch((error) => failChannel(Socket.isSocketError(error) ? unreachable(error) : error)),
        Effect.forkScoped,
    );
    yield* send(ssh.message.open, kind, 0, ssh.window, ssh.packet, ...fields);
    const { remote, packet } = yield* Deferred.await(confirmOpen);
    const sendClose = sendCloseFor(remote);
    yield* Effect.addFinalizer(() => sendClose);
    const credit = ({ length }: Uint8Array) => creditBytes(remote, length);
    const reserve = (need: number) =>
        Effect.tx(
            Effect.gen(function* () {
                const available = yield* Effect.fromResult(yield* TxRef.get(windowBytes));
                const size = Math.min(available, need, packet);
                yield* size === 0 ? Effect.txRetry : TxRef.set(windowBytes, Result.succeed(available - size));
                return size;
            }),
        );
    const sendPiece = (bytes: Uint8Array, offset: number) => Effect.uninterruptibleMask((restore) => Effect.tap(restore(reserve(bytes.length - offset)), (size) => sendChannel(ssh.message.data, remote, bytes.subarray(offset, offset + size))));
    const transmitChunk = Effect.fnUntraced(function* (bytes: Uint8Array): Effect.fn.Return<void, SshError> {
        if ((yield* Ref.get(state)).eofSent) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'write after eof' }, subject)();
        }
        let offset = 0;
        while (offset < bytes.length) {
            offset += yield* sendPiece(bytes, offset);
        }
    });
    const transmit = (bytes: Uint8Array) => writeLock.withPermits(1)(transmitChunk(bytes));
    const transmitAll = (chunks: readonly Uint8Array[]) => writeLock.withPermits(1)(Effect.forEach(chunks, transmitChunk, { discard: true }));
    const eof = Ref.modify(state, (current) => (current.closeSent || current.eofSent ? [false, current] : [true, { ...current, eofSent: true }])).pipe(
        Effect.flatMap((shouldSend) => (shouldSend ? send(ssh.message.eof, remote) : Effect.void)),
        frameLock.withPermits(1),
        writeLock.withPermits(1),
    );
    const discardReply = Ref.update(state, (current) => ({ ...current, discardReplies: current.discardReplies + 1 }));
    const requestReply = (name: string, detail: string, ...body: readonly Field[]) =>
        requestLock.withPermits(1)(
            Effect.uninterruptibleMask((restore) =>
                sendChannel(ssh.message.request, remote, name, true, ...body).pipe(
                    Effect.andThen(
                        restore(Queue.take(replies)).pipe(
                            Effect.onInterrupt(() => discardReply),
                            Effect.filterOrFail(Function.identity, Function.constant(SshError.of({ _tag: 'Refused', detail }, subject)())),
                            Effect.asVoid,
                        ),
                    ),
                ),
            ),
        );
    const notify = (name: string, ...body: readonly Field[]) => sendChannel(ssh.message.request, remote, name, false, ...body);
    return {
        requestReply,
        notify,
        transmit,
        transmitAll,
        status,
        eof,
        close: sendClose,
        signal: (name: string) => notify('signal', normalizeSignal(name)),
        resize: (cols: number, rows: number, widthPx = 0, heightPx = 0) => notify('window-change', cols, rows, widthPx, heightPx),
        stdout: Stream.tap(Stream.fromQueue(data), credit),
        stderr: Stream.tap(Stream.fromQueue(extended), credit),
    };
});
const configureSession = (control: string, subject: string, options: { readonly env?: ChildProcess.CommandOptions['env']; readonly pty?: PtyOptions | undefined; readonly timeout?: Duration.Input | undefined }, start: { readonly name: string; readonly detail: string; readonly body: readonly Field[] }) => {
    const env = Record.toEntries(options.env ?? {}).flatMap(([name, value]) => (value === undefined ? [] : ([[name, Predicate.isString(value) ? value : Redacted.value(value)]] as const)));
    const { pty } = options;
    return withTimeout(
        Effect.gen(function* () {
            const session = yield* openChannel(control, subject, 'session', []);
            yield* Effect.forEach(env, ([name, value]) => session.requestReply('env', `env ${name}`, name, value), { discard: true });
            if (pty !== undefined) {
                yield* session.requestReply('pty-req', 'pty-req', pty.term ?? ssh.defaultPty.term, pty.cols ?? ssh.defaultPty.cols, pty.rows ?? ssh.defaultPty.rows, pty.widthPx ?? ssh.defaultPty.widthPx, pty.heightPx ?? ssh.defaultPty.heightPx, pty.modes ?? ssh.defaultPty.modes);
            }
            yield* session.requestReply(start.name, start.detail, ...start.body);
            return session;
        }),
        subject,
        options.timeout ?? Duration.infinity,
    );
};
const buildSessionHandle = Effect.fnUntraced(function* <E, R>(channel: Effect.Success<ReturnType<typeof configureSession>>, stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R>, closeSignal = true): Effect.fn.Return<SessionHandle<E>, never, Scope.Scope | R> {
    if (closeSignal) {
        yield* Effect.addFinalizer(() => Effect.ignore(Effect.when(channel.signal('TERM'), Effect.map(Deferred.isDone(channel.status), Boolean.not))));
    }
    const base = {
        stdout: channel.stdout,
        stderr: channel.stderr,
        stdin: Sink.forEach<Uint8Array, void, SshError, never>(channel.transmit).pipe(Sink.mapEffect(() => channel.eof)),
        write: channel.transmit,
        eof: channel.eof,
        resize: channel.resize,
        signal: channel.signal,
    };
    if (stdin === 'pipe') {
        return { ...base, exit: Deferred.await(channel.status) };
    }
    if (stdin === undefined) {
        yield* Effect.ignore(channel.eof);
        return { ...base, exit: Deferred.await(channel.status) };
    }
    const stdinFailure = Deferred.makeUnsafe<never, E>();
    const stdinStream = Stream.mapError(stdin, (error) => ({ error }));
    yield* Stream.runForEach(stdinStream, channel.transmit).pipe(
        Effect.catchTag('SshError', Function.constant(Effect.void)),
        Effect.mapError(({ error }) => error),
        Effect.ensuring(Effect.ignore(channel.eof)),
        Effect.onError((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Deferred.failCause(stdinFailure, cause))),
        Effect.ignore,
        Effect.forkScoped,
    );
    const exit = Effect.raceFirst(Deferred.await(stdinFailure), Deferred.await(channel.status)).pipe(
        Effect.filterOrElse(
            () => !Deferred.isDoneUnsafe(stdinFailure),
            () => Deferred.await(stdinFailure),
        ),
    );
    return { ...base, exit };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mux = {
    scoped: acquireScoped,
    check: Effect.fn('Mux.check')(
        function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
            return yield* controlCall(control, subject, timeout, mux.request.alive, [], (reply) => (reply._tag === 'Alive' ? Effect.succeedSome(reply.pid) : reject(subject, reply)));
        },
        Effect.catchReason('SshError', 'Unreachable', () => Effect.succeed(Option.none<number>())),
    ),
    terminate: Effect.fn('Mux.terminate')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        yield* controlCall(control, subject, timeout, mux.request.terminate, [], (reply) => (reply._tag === 'Ok' || reply._tag === 'Closed' ? Effect.void : reject(subject, reply)));
    }),
    stop: Effect.fn('Mux.stop')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        yield* controlCall(control, subject, timeout, mux.request.stop, [], expectOk(subject));
    }),
    forward: Effect.fn('Mux.forward')(function* (control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) {
        return yield* controlCall(control, subject, timeout, mux.request.open, encodeForward(forward), (reply) => {
            if (forward._tag === 'Remote' && forward.bind._tag === 'HostPort' && forward.bind.port === 0) {
                if (reply._tag !== 'RemotePort') {
                    return reject(subject, reply);
                }
                return (reply.port > 0 ? Address.hostPort(forward.bind.host, reply.port) : Result.failVoid).pipe(
                    Result.mapError(SshError.of({ _tag: 'Protocol', detail: `remote port ${reply.port}` }, subject)),
                    Result.map((bind) => Forward.cases.Remote.make({ bind, connect: forward.connect })),
                    Effect.fromResult,
                );
            }
            return reply._tag === 'Ok' ? Effect.succeed(forward) : reject(subject, reply);
        });
    }),
    cancel: Effect.fn('Mux.cancel')(function* (control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) {
        yield* controlCall(control, subject, timeout, mux.request.close, encodeForward(forward), expectOk(subject));
    }),
    info: Effect.fn('Mux.info')(function* (control: string, subject: string, name: 'connection' | 'channels', timeout: Duration.Input = Duration.infinity) {
        return yield* controlCall(control, subject, timeout, mux.request.info, [name], (reply) => (reply._tag === 'ExtInfo' ? Effect.succeed(reply.message) : reject(subject, reply)));
    }),
    proxy: Effect.fn('Mux.proxy')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        const { reply, socket } = yield* connect(control, subject, timeout, mux.request.proxy);
        if (reply._tag !== 'Proxy') {
            return yield* reject(subject, reply);
        }
        return socket;
    }, acquireScoped),
    exec: Effect.fn('Mux.exec')(function* <E = never, R = never>(control: string, subject: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ExecOptions<E, R>) {
        const line = yield* Effect.fromResult(CommandLine.join(words, { format: options?.format ?? 'posix' }));
        const channel = yield* configureSession(control, subject, { env: options?.env, pty: options?.pty, timeout: options?.timeout }, { name: 'exec', detail: 'exec', body: [line] });
        return yield* buildSessionHandle(channel, options?.stdin, options?.closeSignal);
    }, acquireScoped),
    shell: Effect.fn('Mux.shell')(function* <E = never, R = never>(control: string, subject: string, options?: SessionOptions<E, R>) {
        const channel = yield* configureSession(control, subject, { env: options?.env, pty: options?.pty, timeout: options?.timeout }, { name: 'shell', detail: 'shell', body: [] });
        return yield* buildSessionHandle(channel, options?.stdin ?? 'pipe');
    }, acquireScoped),
    subsystem: Effect.fn('Mux.subsystem')(function* (control: string, subject: string, name: string, options?: { readonly maxFrame?: number | undefined; readonly timeout?: Duration.Input | undefined }) {
        const channel = yield* configureSession(control, subject, { timeout: options?.timeout }, { name: 'subsystem', detail: `subsystem ${name}`, body: [name] });
        yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
        const rawPull = yield* Stream.toPull(channel.stdout);
        const pull = Effect.mapError(rawPull, (error) => (Cause.isDone(error) ? SshError.of({ _tag: 'Unreachable', output: `${name} stream closed` }, subject)() : error));
        const maxFrame = options?.maxFrame ?? mux.maxFrame;
        const buffer = Ref.makeUnsafe<Uint8Array>(new Uint8Array());
        const nextFrame = Effect.gen(function* () {
            const header = yield* gather(pull, 4, yield* Ref.get(buffer));
            const length = new SshReader(header).readUint32();
            if (length < 1 || length > maxFrame) {
                return yield* SshError.of({ _tag: 'Protocol', detail: `${name} frame length ${length}` }, subject)();
            }
            const full = yield* gather(pull, 4 + length, header);
            yield* Ref.set(buffer, 4 + length === full.length ? new Uint8Array() : full.subarray(4 + length));
            return full.subarray(4, 4 + length);
        });
        return {
            nextFrame,
            send: (type: number, ...fields: readonly Field[]) => channel.transmit(packFrame([type], fields)),
        };
    }, acquireScoped),
    dial: Effect.fn('Mux.dial')(function* (control: string, subject: string, target: Address.HostPort | NetAddress.UnixPathAddress, timeout: Duration.Input = Duration.infinity) {
        const [kind, ...fields] = Match.valueTags(target, {
            HostPort: ({ host, port }) => ['direct-tcpip', Address.formatHost(host), port, ...ssh.origin] as const,
            UnixPathAddress: ({ path }) => ['direct-streamlocal@openssh.com', path, '', 0] as const,
        });
        const channel = yield* withTimeout(openChannel(control, subject, kind, fields, { ignoreExtended: true }), subject, timeout);
        const write = (chunk: Uint8Array | string | Socket.CloseEvent) => {
            if (Socket.isCloseEvent(chunk)) {
                return Effect.mapError(chunk.code > 1000 ? Effect.andThen(channel.eof, channel.close) : channel.eof, writeSocketError);
            }
            return Effect.mapError(channel.transmit(encodeChunk(chunk)), writeSocketError);
        };
        const writeAll = (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.mapError(channel.transmitAll(chunks.map(encodeChunk)), writeSocketError);
        const reader = Effect.gen(function* () {
            const pull = yield* Stream.toPull(channel.stdout);
            const abort = Deferred.makeUnsafe<never, Socket.SocketError>();
            yield* Effect.addFinalizer(() => Deferred.fail(abort, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) })));
            return {
                pull: Effect.raceFirst(
                    Deferred.await(abort),
                    Effect.mapError(pull, (error) => Socket.SocketError.make({ reason: Cause.isDone(error) ? Socket.SocketCloseError.make({ code: 1000 }) : Socket.SocketReadError.make({ cause: error }) })),
                ),
                upgrade: Socket.SocketUpgradeError.unsupported,
            };
        });
        return Socket.make({
            reader,
            writer: Effect.acquireRelease(Effect.succeed({ write, writeAll }), () => Effect.ignore(channel.eof)),
        });
    }, acquireScoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mux };
