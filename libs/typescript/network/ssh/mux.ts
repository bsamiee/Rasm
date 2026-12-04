import { makeNet } from '@effect/platform-node/NodeSocket';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { type Array, Boolean, Bytes, Cause, Data, Deferred, Duration, Effect, Exit, Function, Match, Number, Option, PlatformError, Predicate, Queue, Record, Redacted, Ref, Result, Scope, Semaphore, Sink, Stream, TxRef } from 'effect';
import { Host as Address, type NetAddress } from 'effect/net';
import { type ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import { Forward } from '#/forward';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | boolean | string | Uint8Array;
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
type SubsystemHandle = Readonly<{
    stdout: Stream.Stream<Uint8Array, SshError>;
    stderr: Stream.Stream<Uint8Array, SshError>;
    write: (bytes: Uint8Array) => Effect.Effect<void, SshError>;
    eof: Effect.Effect<void, SshError>;
    signal: (name: string) => Effect.Effect<void, SshError>;
    exit: Effect.Effect<number, SshError>;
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
const processSignals: Readonly<Record<string, ChildProcess.Signal>> = {
    ABRT: 'SIGABRT',
    ALRM: 'SIGALRM',
    BREAK: 'SIGBREAK',
    BUS: 'SIGBUS',
    CHLD: 'SIGCHLD',
    CONT: 'SIGCONT',
    EMT: 'SIGEMT',
    FPE: 'SIGFPE',
    HUP: 'SIGHUP',
    ILL: 'SIGILL',
    INFO: 'SIGINFO',
    INT: 'SIGINT',
    IO: 'SIGIO',
    IOT: 'SIGIOT',
    KILL: 'SIGKILL',
    LOST: 'SIGLOST',
    PIPE: 'SIGPIPE',
    POLL: 'SIGPOLL',
    PROF: 'SIGPROF',
    PWR: 'SIGPWR',
    QUIT: 'SIGQUIT',
    SEGV: 'SIGSEGV',
    STKFLT: 'SIGSTKFLT',
    STOP: 'SIGSTOP',
    SYS: 'SIGSYS',
    TERM: 'SIGTERM',
    TRAP: 'SIGTRAP',
    TSTP: 'SIGTSTP',
    TTIN: 'SIGTTIN',
    TTOU: 'SIGTTOU',
    UNUSED: 'SIGUNUSED',
    URG: 'SIGURG',
    USR1: 'SIGUSR1',
    USR2: 'SIGUSR2',
    VTALRM: 'SIGVTALRM',
    WINCH: 'SIGWINCH',
    XCPU: 'SIGXCPU',
    XFSZ: 'SIGXFSZ',
};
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
        } else if (Predicate.isBoolean(field)) {
            writer.writeUint8(field ? 1 : 0);
        } else if (Predicate.isString(field)) {
            writer.writeString(field);
        } else {
            writer.writeUint32(field.length);
            writer.writeBytes(field);
        }
    }
    const end = writer.getOffset();
    writer.seek(0);
    writer.writeUint32(end - 4);
    writer.seek(end);
    return writer.toUint8Array();
};
const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());
const gather = Effect.fnUntraced(function* (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, need: number, initial: Uint8Array) {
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
        yield* length > mux.maxFrame ? SshError.of({ _tag: 'Protocol', detail: `frame length ${length}` }, subject)() : Effect.void;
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
        const parsed = yield* Result.try({ try: () => parser(reader), catch: () => `${code} length ${frame.length}` });
        yield* parsed._tag === 'Proxy' || rest.length === 0 ? Result.void : Result.fail(`${code} trailing ${rest.length}`);
        return [parsed, rest] as const;
    });
const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>) {
    const scope = yield* Scope.fork(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const makeScopedReader = Effect.fnUntraced(function* (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, initial: Uint8Array) {
    const abort = yield* Deferred.make<never, Socket.SocketError>();
    const leftover = yield* Ref.make(initial);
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
        const rawReader = yield* raw.reader;
        const baseSocket = Socket.make({ reader: Effect.succeed(rawReader), writer: raw.writer });
        const [pull, writer] = yield* Effect.all([Socket.readerBytes(baseSocket), baseSocket.writer]);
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

// --- [CHANNEL]

const normalizeSignal = (name: string) => {
    const [base = ''] = name.split('@');
    const upper = base.toUpperCase();
    return upper.startsWith('SIG') ? upper.slice(3) : upper;
};
const toProcessSignal = (sshSignal: string): ChildProcess.Signal => Option.getOrElse(Record.get(processSignals, normalizeSignal(sshSignal)), () => 'SIGTERM' as const);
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
                return parser(reader);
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
    yield* reply._tag === 'Proxy' ? Effect.void : reject(subject, reply);
    const [confirmOpen, replies, data, extended, status, windowBytes, windowDelta, requestLock, writeLock, frameLock, eofSent, closeSent, remoteClosed, discardReplies] = yield* Effect.all([
        Deferred.make<{ readonly remote: number; readonly packet: number }, SshError>(),
        Queue.unbounded<boolean, SshError>(),
        Queue.unbounded<Uint8Array, SshError | Cause.Done>(),
        Queue.unbounded<Uint8Array, SshError | Cause.Done>(),
        Deferred.make<number, SshError>(),
        TxRef.make<Result.Result<number, SshError>>(Result.succeed(0)),
        Ref.make(0),
        Semaphore.make(1),
        Semaphore.make(1),
        Semaphore.make(1),
        Ref.make(false),
        Ref.make(false),
        Ref.make(false),
        Ref.make(0),
    ]);
    const send = (type: number, ...body: readonly Field[]) => Effect.mapError(writer.write(packFrame([0, type], body)), unreachable);
    const sendChannel = (type: number, ...body: readonly Field[]) =>
        Ref.get(closeSent).pipe(
            Effect.flatMap((closed) => (closed ? SshError.of({ _tag: 'Protocol', detail: 'channel closed' }, subject)() : send(type, ...body))),
            frameLock.withPermits(1),
        );
    const failChannel = (error: SshError) => Effect.all([Deferred.fail(confirmOpen, error), Queue.fail(replies, error), Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), TxRef.set(windowBytes, Result.fail(error))], { discard: true });
    const closeOutputs = Effect.all([Ref.set(remoteClosed, true), Queue.end(data), Queue.end(extended)], { discard: true });
    const sendCloseFor = (remote: number) => frameLock.withPermits(1)(Effect.flatMap(Ref.getAndSet(closeSent, true), (alreadySent) => (alreadySent ? Effect.void : Effect.ignore(send(ssh.message.close, remote)))));
    const requireOpen = Effect.gen(function* () {
        const opened = yield* Deferred.poll(confirmOpen);
        return yield* Option.match(opened, {
            onNone: () => SshError.of({ _tag: 'Protocol', detail: 'message before open' }, subject)(),
            onSome: Function.identity,
        });
    });
    const creditBytes = Effect.fnUntraced(function* (remote: number, length: number) {
        if (yield* Ref.get(remoteClosed)) {
            return;
        }
        const due = yield* Ref.modify(windowDelta, (total) => (total + length >= ssh.window / 2 ? [total + length, 0] : [0, total + length]));
        yield* due > 0 ? Effect.ignore(sendChannel(ssh.message.windowAdjust, remote, due)) : Effect.void;
    });
    const dispatch = ChannelMessage.$match({
        OpenConfirmation: Effect.fnUntraced(function* ({ remote, window, packet }) {
            yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: 'duplicate open confirmation' }, subject)(), Deferred.isDone(confirmOpen));
            yield* TxRef.set(windowBytes, Result.succeed(window));
            yield* Deferred.succeed(confirmOpen, { remote, packet });
        }),
        OpenFailure: ({ detail }) => Deferred.fail(confirmOpen, SshError.of({ _tag: 'Refused', detail }, subject)()),
        WindowAdjust: Effect.fnUntraced(function* ({ bytes }) {
            yield* requireOpen;
            const overflowed = yield* Effect.tx(
                Effect.gen(function* () {
                    const current = yield* TxRef.get(windowBytes);
                    if (Result.isFailure(current)) {
                        return false;
                    }
                    const next = current.success + bytes;
                    if (next > maxUint32) {
                        return true;
                    }
                    yield* TxRef.set(windowBytes, Result.succeed(next));
                    return false;
                }),
            );
            yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: 'window overflow' }, subject)(), Effect.succeed(overflowed));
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
            if (Option.isSome(opened)) {
                const outcome = yield* Effect.exit(opened.value);
                if (Exit.isSuccess(outcome)) {
                    yield* sendCloseFor(outcome.value.remote);
                }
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
            const dropped = yield* Ref.modify(discardReplies, (count) => (count > 0 ? [true, count - 1] : [false, 0]));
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
    const transmitChunk = Effect.fnUntraced(function* (bytes: Uint8Array) {
        yield* Effect.when(SshError.of({ _tag: 'Protocol', detail: 'write after eof' }, subject)(), Ref.get(eofSent));
        let offset = 0;
        while (offset < bytes.length) {
            offset += yield* sendPiece(bytes, offset);
        }
    });
    const transmit = (bytes: Uint8Array) => writeLock.withPermits(1)(transmitChunk(bytes));
    const transmitAll = (chunks: readonly Uint8Array[]) => writeLock.withPermits(1)(Effect.forEach(chunks, transmitChunk, { discard: true }));
    const eof = Effect.gen(function* () {
        if ((yield* Ref.get(closeSent)) || (yield* Ref.getAndSet(eofSent, true))) {
            return;
        }
        yield* send(ssh.message.eof, remote);
    }).pipe(frameLock.withPermits(1), writeLock.withPermits(1));
    const awaitReply = (detail: string) =>
        Queue.take(replies).pipe(
            Effect.onInterrupt(() => Ref.update(discardReplies, Number.sum(1))),
            Effect.filterOrFail(Function.identity, Function.constant(SshError.of({ _tag: 'Refused', detail }, subject)())),
        );
    const requestReply = (name: string, detail: string, ...body: readonly Field[]) => requestLock.withPermits(1)(Effect.andThen(sendChannel(ssh.message.request, remote, name, true, ...body), awaitReply(detail)));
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
const buildSessionHandle = Effect.fnUntraced(function* <E, R>(channel: Effect.Success<ReturnType<typeof configureSession>>, stdinMode: 'pipe' | 'eof' | Stream.Stream<Uint8Array, E, R>): Effect.fn.Return<SessionHandle<E>, never, Scope.Scope | R> {
    yield* Effect.addFinalizer(() => Effect.ignore(Effect.when(channel.signal('TERM'), Effect.map(Deferred.isDone(channel.status), Boolean.not))));
    const base = {
        stdout: channel.stdout,
        stderr: channel.stderr,
        stdin: Sink.forEach<Uint8Array, void, SshError, never>(channel.transmit).pipe(Sink.mapEffect(() => channel.eof)),
        write: channel.transmit,
        eof: channel.eof,
        resize: channel.resize,
        signal: channel.signal,
    };
    if (stdinMode === 'pipe') {
        return { ...base, exit: Deferred.await(channel.status) };
    }
    if (stdinMode === 'eof') {
        yield* Effect.ignore(channel.eof);
        return { ...base, exit: Deferred.await(channel.status) };
    }
    const stdinFailure = yield* Deferred.make<never, E>();
    const stdinStream = Stream.mapError(stdinMode, (error) => ({ error }));
    yield* Stream.runForEach(stdinStream, channel.transmit).pipe(
        Effect.catchTag('SshError', Function.constant(Effect.void)),
        Effect.mapError(({ error }) => error),
        Effect.ensuring(Effect.ignore(channel.eof)),
        Effect.onError((cause) => Deferred.failCause(stdinFailure, cause)),
        Effect.ignore,
        Effect.forkScoped,
    );
    const exit = Effect.raceFirst(Deferred.await(stdinFailure), Deferred.await(channel.status)).pipe(Effect.flatMap((code) => Effect.flatMap(Deferred.isDone(stdinFailure), (failed) => (failed ? Deferred.await(stdinFailure) : Effect.succeed(code)))));
    return { ...base, exit };
});

// --- [MUX]

const Mux = {
    check: Effect.fn('Mux.check')(
        function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
            const { reply } = yield* connect(control, subject, timeout, mux.request.alive);
            return reply._tag === 'Alive' ? Option.some(reply.pid) : yield* reject(subject, reply);
        },
        Effect.scoped,
        Effect.catchReason('SshError', 'Unreachable', () => Effect.succeed(Option.none<number>())),
    ),
    terminate: Effect.fn('Mux.terminate')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        const { reply } = yield* connect(control, subject, timeout, mux.request.terminate);
        yield* reply._tag === 'Ok' || reply._tag === 'Closed' ? Effect.void : reject(subject, reply);
    }, Effect.scoped),
    stop: Effect.fn('Mux.stop')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        const { reply } = yield* connect(control, subject, timeout, mux.request.stop);
        yield* reply._tag === 'Ok' ? Effect.void : reject(subject, reply);
    }, Effect.scoped),
    forward: Effect.fn('Mux.forward')(function* (control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) {
        const { reply } = yield* connect(control, subject, timeout, mux.request.open, ...encodeForward(forward));
        if (forward._tag === 'Remote' && forward.bind._tag === 'HostPort' && forward.bind.port === 0) {
            const port = reply._tag === 'RemotePort' ? reply.port : yield* reject(subject, reply);
            const bind = yield* (port > 0 ? Address.hostPort(forward.bind.host, port) : Result.failVoid).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: `remote port ${port}` }, subject)), Effect.fromResult);
            return Forward.cases.Remote.make({ bind, connect: forward.connect });
        }
        yield* reply._tag === 'Ok' ? Effect.void : reject(subject, reply);
        return forward;
    }, Effect.scoped),
    cancel: Effect.fn('Mux.cancel')(function* (control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) {
        const { reply } = yield* connect(control, subject, timeout, mux.request.close, ...encodeForward(forward));
        yield* reply._tag === 'Ok' ? Effect.void : reject(subject, reply);
    }, Effect.scoped),
    info: Effect.fn('Mux.info')(function* (control: string, subject: string, name: 'connection' | 'channels', timeout: Duration.Input = Duration.infinity) {
        const { reply } = yield* connect(control, subject, timeout, mux.request.info, name);
        return reply._tag === 'ExtInfo' ? reply.message : yield* reject(subject, reply);
    }, Effect.scoped),
    proxy: Effect.fn('Mux.proxy')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        const { reply, socket } = yield* connect(control, subject, timeout, mux.request.proxy);
        yield* reply._tag === 'Proxy' ? Effect.void : reject(subject, reply);
        return socket;
    }, acquireScoped),
    exec: Effect.fn('Mux.exec')(function* <E = never, R = never>(control: string, subject: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: ExecOptions<E, R>) {
        const line = yield* Effect.fromResult(CommandLine.join(words, { format: options?.format ?? 'posix' }));
        const channel = yield* configureSession(control, subject, { env: options?.env, pty: options?.pty, timeout: options?.timeout }, { name: 'exec', detail: 'exec', body: [line] });
        return yield* buildSessionHandle(channel, options?.stdin ?? 'eof');
    }, acquireScoped),
    shell: Effect.fn('Mux.shell')(function* <E = never, R = never>(control: string, subject: string, options?: SessionOptions<E, R>) {
        const channel = yield* configureSession(control, subject, { env: options?.env, pty: options?.pty, timeout: options?.timeout }, { name: 'shell', detail: 'shell', body: [] });
        return yield* buildSessionHandle(channel, options?.stdin ?? 'pipe');
    }, acquireScoped),
    subsystem: Effect.fn('Mux.subsystem')(function* (control: string, subject: string, name: string, options?: { readonly timeout?: Duration.Input | undefined }) {
        const channel = yield* configureSession(control, subject, { timeout: options?.timeout }, { name: 'subsystem', detail: `subsystem ${name}`, body: [name] });
        return {
            stdout: channel.stdout,
            stderr: channel.stderr,
            write: channel.transmit,
            eof: channel.eof,
            signal: channel.signal,
            exit: Deferred.await(channel.status),
        } satisfies SubsystemHandle;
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
            const abort = yield* Deferred.make<never, Socket.SocketError>();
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
    toChildProcessHandle: Effect.fn('Mux.toChildProcessHandle')(function* (session: SessionHandle<PlatformError.PlatformError>, options?: { readonly pid?: number | undefined }) {
        const settled = yield* Deferred.make<ChildProcessSpawner.ExitStatus, PlatformError.PlatformError>();
        yield* Effect.exit(session.exit).pipe(
            Effect.flatMap(
                Exit.match({
                    onSuccess: (code) => Deferred.succeed(settled, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(code) }),
                    onFailure: (cause) => {
                        const failure = Cause.findErrorOption(cause);
                        if (Option.isSome(failure)) {
                            const error = failure.value;
                            if (PlatformError.isPlatformError(error)) {
                                return Deferred.fail(settled, error);
                            }
                            return error.reason._tag === 'Signal' ? Deferred.succeed(settled, { _tag: 'Signaled', signal: toProcessSignal(error.reason.signal) }) : Deferred.fail(settled, error.toPlatformError('ChildProcessSpawner', 'exitStatus'));
                        }
                        const defect = Cause.squash(cause);
                        return Deferred.failCause(settled, Cause.die(defect));
                    },
                }),
            ),
            Effect.forkScoped,
        );
        const exitStatus = Deferred.await(settled);
        const exitCode = Effect.flatMap(exitStatus, (status) => (status._tag === 'Exited' ? Effect.succeed(status.code) : Effect.fail(PlatformError.systemError({ _tag: 'Unknown', module: 'ChildProcessSpawner', method: 'exitCode', description: `Process interrupted due to receipt of signal: '${status.signal}'` }))));
        const stdout = Stream.mapError(session.stdout, (error) => error.toPlatformError('ChildProcessSpawner', 'stdout'));
        const stderr = Stream.mapError(session.stderr, (error) => error.toPlatformError('ChildProcessSpawner', 'stderr'));
        return ChildProcessSpawner.makeHandle({
            pid: ChildProcessSpawner.ProcessId(options?.pid ?? 0),
            exitCode,
            exitStatus,
            isRunning: Effect.flatMap(Deferred.isDone(settled), (done) => (done ? Effect.as(exitStatus, false) : Effect.succeed(true))),
            kill: Effect.fnUntraced(function* (killOptions) {
                if (yield* Deferred.isDone(settled)) {
                    return;
                }
                yield* session.signal(killOptions?.killSignal ?? 'SIGTERM').pipe(Effect.mapError((error) => error.toPlatformError('ChildProcessSpawner', 'kill')));
                if (killOptions?.forceKillAfter !== undefined) {
                    const outcome = yield* Effect.timeoutOption(Effect.exit(exitStatus), killOptions.forceKillAfter);
                    if (Option.isNone(outcome)) {
                        yield* Effect.ignore(session.signal('SIGKILL'));
                    }
                }
            }),
            stdin: Sink.mapError(session.stdin, (error) => error.toPlatformError('ChildProcessSpawner', 'stdin')),
            stdout,
            stderr,
            all: Stream.merge(stdout, stderr),
            getInputFd: () => Sink.drain,
            getOutputFd: () => Stream.empty,
            unref: Effect.succeed(Effect.void),
        });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mux };
