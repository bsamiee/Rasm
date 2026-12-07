import { makeNet } from '@effect/platform-node/NodeSocket';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Array, Boolean, Bytes, Cause, Data, Deferred, Duration, Effect, Exit, Function, Match, Option, Predicate, Queue, Record, Redacted, Ref, Result, Scope, Semaphore, Sink, Stream, String, Struct, TxRef } from 'effect';
import { Host as Address, type NetAddress } from 'effect/net';
import { type ChildProcess, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import { Forward } from '#/forward';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | boolean | string | Uint8Array | { readonly raw: Uint8Array };
type PtyOptions = {
    readonly term?: string | undefined;
    readonly cols?: number | undefined;
    readonly rows?: number | undefined;
    readonly widthPx?: number | undefined;
    readonly heightPx?: number | undefined;
    readonly modes?: Uint8Array | undefined;
};
type SessionOptions<E = never, R = never> = {
    readonly env?: ChildProcess.CommandOptions['env'];
    readonly stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R> | undefined;
    readonly pty?: PtyOptions | undefined;
    readonly timeout?: Duration.Input | undefined;
};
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

const mux = {
    version: 4,
    id: 0,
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
        } else if (Predicate.isUint8Array(field)) {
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
    if (initial.length >= need) {
        return initial;
    }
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
const readFrame = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, subject: string, maxFrame = 256 * 1024, minLength = 0, label?: string) =>
    Effect.fnUntraced(function* (buffer: Uint8Array) {
        const header = yield* gather(pull, 4, buffer);
        const length = new SshReader(header).readUint32();
        if (length < minLength || length > maxFrame) {
            return yield* SshError.of({ _tag: 'Protocol', detail: label === undefined ? `frame length ${length}` : `${label} frame length ${length}` }, subject)();
        }
        const packet = yield* gather(pull, 4 + length, header);
        return [packet.subarray(4, 4 + length), 4 + length === packet.length ? new Uint8Array() : packet.subarray(4 + length)] as const;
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
        yield* reader.remaining() === 0 ? Result.void : Result.fail(`${code} length ${frame.length}`);
        yield* MuxReply.$is('Proxy')(parsed) || rest.length === 0 ? Result.void : Result.fail(`${code} trailing ${rest.length}`);
        return [parsed, rest] as const;
    });
const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>): Effect.fn.Return<A, E, R | Scope.Scope> {
    const scope = Scope.forkUnsafe(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const makeScopedReader = Effect.fnUntraced(function* (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, initial?: Uint8Array) {
    const abort = Deferred.makeUnsafe<never, Socket.SocketError>();
    const leftover = initial !== undefined && initial.length > 0 ? Ref.makeUnsafe(Option.some(initial)) : undefined;
    yield* Effect.addFinalizer(() => Deferred.fail(abort, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) })));
    const next = abort.pipe(Deferred.await, Effect.raceFirst(pull));
    return {
        pull: leftover === undefined ? next : Ref.getAndSet(leftover, Option.none()).pipe(Effect.flatMap(Option.match({ onSome: (pending) => Effect.succeed([pending] as const), onNone: () => next }))),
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
        if (hello.length < 8) {
            return yield* protocol(`hello length ${hello.length}`);
        }
        const helloReader = new SshReader(hello);
        const [helloType, helloVersion] = [helloReader.readUint32(), helloReader.readUint32()];
        if (helloType !== mux.request.hello || helloVersion !== mux.version) {
            return yield* protocol(`hello 0x${helloType.toString(16).padStart(8, '0')} version ${helloVersion}`);
        }
        yield* writer.write(packFrame([], [type, mux.id, ...body]));
        const [reply, rest] = yield* nextFrame(buffer).pipe(
            Effect.flatMap((packet) => decodeReply(packet).pipe(Result.mapError(protocol), Effect.fromResult)),
            Effect.catchReason('SocketError', 'SocketCloseError', () => Effect.succeed([MuxReply.Closed(), new Uint8Array()] as const)),
        );
        return { reply, rest, pull, writer, rawWriter: raw.writer };
    },
    (effect, _control, subject, timeout) => effect.pipe(Effect.timeout(timeout), Effect.catchTag(['SocketError', 'TimeoutError'], SshError.of({ _tag: 'Unreachable' }, subject))),
);
const reject = (subject: string, reply: MuxReply): SshError =>
    Match.value(reply).pipe(
        Match.tags({
            Refused: ({ detail }) => SshError.of({ _tag: 'Refused', detail }, subject)(),
            Closed: () => SshError.of({ _tag: 'Unreachable' }, subject)(),
        }),
        Match.orElse(({ _tag }) => SshError.of({ _tag: 'Protocol', detail: `reply ${_tag}` }, subject)()),
    );
const controlReply = (control: string, subject: string, timeout: Duration.Input, type: number, body: readonly (number | string)[] = []) => connect(control, subject, timeout, type, ...body).pipe(Effect.map(Struct.get('reply')), Effect.scoped);

// --- [CHANNEL]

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
    [
        ssh.message.request,
        (reader) => {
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
        },
    ],
    [ssh.message.success, () => ChannelMessage.Reply({ ok: true })],
    [ssh.message.failure, () => ChannelMessage.Reply({ ok: false })],
]);
const decodeChannel = (frame: Uint8Array, subject: string) =>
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
            if (!ChannelMessage.$is('Request')(parsed) && reader.remaining() !== 0) {
                throw new Error(`trailing ${reader.remaining()}`);
            }
            return parsed;
        },
        catch: SshError.of({ _tag: 'Protocol', detail: `message ${frame.subarray(0, 2).join(' ')} length ${frame.length}` }, subject),
    });
const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk);
const writeSocketError = (cause: SshError) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
const readSocketError = (error: SshError | Cause.Done) => Socket.SocketError.make({ reason: Cause.isDone(error) ? Socket.SocketCloseError.make({ code: 1000 }) : Socket.SocketReadError.make({ cause: error }) });
const withTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, subject: string, timeout: Duration.Input) => effect.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, subject)));
const addWindowBytes =
    (bytes: number) =>
    (current: Result.Result<number, SshError>): [boolean, Result.Result<number, SshError>] =>
        Result.match(current, {
            onFailure: () => [false, current],
            onSuccess: (available) => (available + bytes > 0xff_ff_ff_ff ? [true, current] : [false, Result.succeed(available + bytes)]),
        });
const removeEntry = <A>(list: readonly A[], target: A) => list.filter((entry) => entry !== target);
const reserveWindow = (windowBytes: TxRef.TxRef<Result.Result<number, SshError>>, need: number, packet: number) =>
    Effect.tx(
        Effect.gen(function* () {
            const available = yield* Effect.fromResult(yield* TxRef.get(windowBytes));
            const size = Math.min(available, need, packet);
            yield* size === 0 ? Effect.txRetry : TxRef.set(windowBytes, Result.succeed(available - size));
            return size;
        }),
    );
const sendWindowedSlice = (windowBytes: TxRef.TxRef<Result.Result<number, SshError>>, packet: number, bytes: Uint8Array, start: number, sendSlice: (slice: Uint8Array) => Effect.Effect<void, SshError>) =>
    Effect.uninterruptibleMask((restore) => Effect.tap(restore(reserveWindow(windowBytes, bytes.length - start, packet)), (size) => sendSlice(bytes.subarray(start, start + size))));
const openChannel = Effect.fnUntraced(function* (control: string, subject: string, kind: string, fields: readonly Field[], ignoreExtended?: boolean) {
    const unreachable = SshError.of({ _tag: 'Unreachable' }, subject);
    const { reply, rest, pull, writer } = yield* connect(control, subject, Duration.infinity, mux.request.proxy);
    if (!MuxReply.$is('Proxy')(reply)) {
        return yield* reject(subject, reply);
    }
    const confirmOpen = Deferred.makeUnsafe<{ readonly remote: number; readonly packet: number }, SshError>();
    const status = Deferred.makeUnsafe<number, SshError>();
    const windowBytes = TxRef.makeUnsafe<Result.Result<number, SshError>>(Result.succeed(0));
    const state = Ref.makeUnsafe<{
        readonly windowDelta: number;
        readonly eofSent: boolean;
        readonly closeSent: boolean;
        readonly remoteClosed: boolean;
        readonly failure: Option.Option<SshError>;
        readonly pendingReplies: readonly Deferred.Deferred<boolean, SshError>[];
    }>({
        windowDelta: 0,
        eofSent: false,
        closeSent: false,
        remoteClosed: false,
        failure: Option.none(),
        pendingReplies: [],
    });
    const requestLock = Semaphore.makeUnsafe(1);
    const writeLock = Semaphore.makeUnsafe(1);
    const frameLock = Semaphore.makeUnsafe(1);
    const [data, extended] = yield* Effect.all([Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>()]);
    const send = (type: number, ...body: readonly Field[]) => Effect.mapError(writer.write(packFrame([0, type], body)), unreachable);
    const sendChannel = (type: number, ...body: readonly Field[]) =>
        Ref.get(state).pipe(
            Effect.flatMap(({ closeSent }) => (closeSent ? SshError.of({ _tag: 'Protocol', detail: 'channel closed' }, subject)() : send(type, ...body))),
            frameLock.withPermit,
        );
    const failChannel = (error: SshError) =>
        Ref.modify(state, (current) => [current.pendingReplies, { ...current, failure: Option.orElseSome(current.failure, Function.constant(error)), pendingReplies: [] }]).pipe(
            Effect.flatMap((waiters) => Effect.all([Deferred.fail(confirmOpen, error), Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), TxRef.set(windowBytes, Result.fail(error)), Effect.forEach(waiters, Deferred.fail(error), { discard: true })], { discard: true })),
        );
    const closeOutputs = Effect.all([Ref.update(state, (current) => ({ ...current, remoteClosed: true })), Queue.end(data), Queue.end(extended)], { discard: true });
    const sendCloseFor = (remote: number) =>
        Ref.modify(state, (current) => (current.closeSent ? ([false, current] as const) : ([true, { ...current, closeSent: true }] as const))).pipe(
            Effect.flatMap((shouldSend) => (shouldSend ? Effect.ignore(send(ssh.message.close, remote)) : Effect.void)),
            Effect.uninterruptible,
            frameLock.withPermit,
        );
    const requireOpen = confirmOpen.pipe(Deferred.poll, Effect.flatMap(Option.getOrElse(() => SshError.of({ _tag: 'Protocol', detail: 'message before open' }, subject)())));
    const creditBytes = (remote: number, length: number) =>
        Ref.modify(state, (current) => {
            if (current.remoteClosed) {
                return [0, current] as const;
            }
            const next = current.windowDelta + length;
            return next >= ssh.window / 2 ? ([next, { ...current, windowDelta: 0 }] as const) : ([0, { ...current, windowDelta: next }] as const);
        }).pipe(
            Effect.flatMap((due) => (due > 0 ? Effect.ignore(sendChannel(ssh.message.windowAdjust, remote, due)) : Effect.void)),
            Effect.uninterruptible,
        );
    const dispatch = ChannelMessage.$match({
        OpenConfirmation: ({ remote, window, packet }) =>
            Effect.suspend(() => (Deferred.isDoneUnsafe(confirmOpen) ? SshError.of({ _tag: 'Protocol', detail: 'duplicate open confirmation' }, subject)() : TxRef.set(windowBytes, Result.succeed(window)).pipe(Effect.andThen(Deferred.succeed(confirmOpen, { remote, packet })), Effect.asVoid))),
        OpenFailure: ({ detail }) => Deferred.fail(confirmOpen, SshError.of({ _tag: 'Refused', detail }, subject)()).pipe(Effect.flatMap((failed) => (failed ? Effect.void : failChannel(SshError.of({ _tag: 'Protocol', detail: `unexpected open failure: ${detail}` }, subject)())))),
        WindowAdjust: ({ bytes }) =>
            Effect.andThen(requireOpen, TxRef.modify(windowBytes, addWindowBytes(bytes))).pipe(
                Effect.filterOrFail(Boolean.not, () => SshError.of({ _tag: 'Protocol', detail: 'window overflow' }, subject)()),
                Effect.asVoid,
            ),
        Data: ({ bytes }) => Effect.andThen(requireOpen, Queue.offer(data, bytes)).pipe(Effect.asVoid),
        ExtendedData: ({ dataType, bytes }) => Effect.flatMap(requireOpen, ({ remote }) => (ignoreExtended !== true && dataType === ssh.stderrType ? Queue.offer(extended, bytes).pipe(Effect.asVoid) : creditBytes(remote, bytes.length))),
        Eof: () => Effect.andThen(requireOpen, closeOutputs),
        Close: Effect.fnUntraced(function* () {
            const opened = yield* Deferred.poll(confirmOpen);
            yield* closeOutputs;
            const target = Option.isSome(opened) ? yield* Effect.option(opened.value) : Option.none();
            if (Option.isSome(target)) {
                yield* sendCloseFor(target.value.remote);
            }
            yield* failChannel(SshError.of({ _tag: 'Protocol', detail: 'close' }, subject)());
        }),
        ExitStatus: ({ code }) => Effect.andThen(requireOpen, Deferred.succeed(status, code)).pipe(Effect.asVoid),
        ExitSignal: ({ signal }) => Effect.andThen(requireOpen, Deferred.fail(status, SshError.of({ _tag: 'Signal', signal }, subject)())).pipe(Effect.asVoid),
        Request: ({ reply: wantReply }) => Effect.flatMap(requireOpen, ({ remote }) => (wantReply ? Effect.ignore(sendChannel(ssh.message.failure, remote)) : Effect.void)),
        Reply: ({ ok }) =>
            Effect.andThen(
                requireOpen,
                Ref.modify(state, (current) => (current.pendingReplies.length === 0 ? ([Option.none(), current] as const) : ([Option.fromUndefinedOr(current.pendingReplies[0]), { ...current, pendingReplies: current.pendingReplies.slice(1) }] as const))),
            ).pipe(
                Effect.flatMap(
                    Option.match({
                        onNone: () => SshError.of({ _tag: 'Protocol', detail: 'unexpected reply' }, subject)(),
                        onSome: (waiter) => Deferred.succeed(waiter, ok).pipe(Effect.asVoid),
                    }),
                ),
            ),
    });
    yield* Stream.unfold(rest, readFrame(pull, subject)).pipe(
        Stream.mapEffect((frame) => Effect.fromResult(decodeChannel(frame, subject))),
        Stream.takeUntil(Predicate.or(ChannelMessage.$is('Close'), ChannelMessage.$is('OpenFailure'))),
        Stream.runForEach(dispatch),
        Effect.catch((error) => failChannel(Socket.isSocketError(error) ? unreachable(error) : error)),
        Effect.tapDefect(() => failChannel(unreachable())),
        Effect.tapCause(Effect.logError),
        Effect.forkScoped,
    );
    yield* send(ssh.message.open, kind, 0, ssh.window, ssh.packet, ...fields);
    const { remote, packet } = yield* Deferred.await(confirmOpen);
    const sendClose = sendCloseFor(remote);
    yield* Effect.addFinalizer(() => sendClose);
    const credit = ({ length }: Uint8Array) => creditBytes(remote, length);
    const sendDataSlice = (slice: Uint8Array) => sendChannel(ssh.message.data, remote, slice);
    const abortMidFrame = () => Effect.andThen(sendClose, failChannel(SshError.of({ _tag: 'Protocol', detail: 'interrupted mid-frame' }, subject)()));
    const transmitChunk = Effect.fnUntraced(function* (bytes: Uint8Array) {
        const { eofSent } = yield* Ref.get(state);
        if (eofSent) {
            return yield* SshError.of({ _tag: 'Protocol', detail: 'write after eof' }, subject)();
        }
        let offset = 0;
        while (offset < bytes.length) {
            const sendNext = sendWindowedSlice(windowBytes, packet, bytes, offset, sendDataSlice);
            const size = yield* offset > 0 ? Effect.onInterrupt(sendNext, abortMidFrame) : sendNext;
            offset += size;
        }
    });
    const eof = Ref.modify(state, (current) => (current.closeSent || current.eofSent ? ([false, current] as const) : ([true, { ...current, eofSent: true }] as const))).pipe(
        Effect.flatMap((shouldSend) => (shouldSend ? send(ssh.message.eof, remote) : Effect.void)),
        Effect.uninterruptible,
        frameLock.withPermit,
        writeLock.withPermit,
    );
    const queueRequest = (name: string, replyWaiter: Deferred.Deferred<boolean, SshError>, body: readonly Field[]) =>
        Ref.modify(state, (current) => {
            if (Option.isSome(current.failure)) {
                return [current.failure, current];
            }
            if (current.closeSent) {
                return [Option.some(SshError.of({ _tag: 'Protocol', detail: 'channel closed' }, subject)()), current];
            }
            return [Option.none<SshError>(), { ...current, pendingReplies: [...current.pendingReplies, replyWaiter] }];
        }).pipe(Effect.flatMap(Option.match({ onNone: () => send(ssh.message.request, remote, name, true, ...body), onSome: Function.identity })), Effect.onError(Function.constant(Ref.update(state, (current) => ({ ...current, pendingReplies: removeEntry(current.pendingReplies, replyWaiter) })))), frameLock.withPermit);
    const requestReply = (name: string, detail: string, ...body: readonly Field[]) => {
        const replyWaiter = Deferred.makeUnsafe<boolean, SshError>();
        return requestLock.withPermit(Effect.uninterruptibleMask((restore) => queueRequest(name, replyWaiter, body).pipe(Effect.andThen(restore(Deferred.await(replyWaiter)))))).pipe(
            Effect.filterOrFail(Function.identity, () => SshError.of({ _tag: 'Refused', detail }, subject)()),
            Effect.asVoid,
        );
    };
    return {
        requestReply,
        transmit: (bytes: Uint8Array) => writeLock.withPermit(transmitChunk(bytes)),
        transmitAll: (chunks: readonly Uint8Array[]) => writeLock.withPermit(Effect.forEach(chunks, transmitChunk, { discard: true })),
        status,
        eof,
        close: sendClose,
        signal: (name: string) => sendChannel(ssh.message.request, remote, 'signal', false, Array.headNonEmpty(String.split(name, '@')).toUpperCase().replace(/^SIG/u, '')),
        resize: (cols: number, rows: number, widthPx = 0, heightPx = 0) => sendChannel(ssh.message.request, remote, 'window-change', false, cols, rows, widthPx, heightPx),
        stdout: Stream.tap(Stream.fromQueue(data), credit),
        stderr: Stream.tap(Stream.fromQueue(extended), credit),
    };
});
const configureSession = Effect.fnUntraced(
    function* (control: string, subject: string, options: Pick<SessionOptions, 'env' | 'pty' | 'timeout'> | undefined, name: string, detail: string, ...body: readonly Field[]) {
        const session = yield* openChannel(control, subject, 'session', []);
        const envRequests = Record.collect(Record.filter(options?.env ?? {}, Predicate.isNotUndefined), (key, value) => session.requestReply('env', `env ${key}`, key, Predicate.isString(value) ? value : Redacted.value(value)));
        yield* Effect.all(envRequests, { discard: true });
        if (options?.pty !== undefined) {
            const { term = 'xterm-256color', cols = 80, rows = 24, widthPx = 0, heightPx = 0, modes = Uint8Array.of(0) } = options.pty;
            yield* session.requestReply('pty-req', 'pty-req', term, cols, rows, widthPx, heightPx, modes);
        }
        yield* session.requestReply(name, detail, ...body);
        return session;
    },
    (effect, _control, subject, options) => withTimeout(effect, subject, options?.timeout ?? Duration.infinity),
);
const buildSessionHandle = Effect.fnUntraced(function* <E, R>(channel: Effect.Success<ReturnType<typeof openChannel>>, stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R>, closeSignal = true) {
    if (closeSignal) {
        yield* Effect.addFinalizer(() => channel.signal('TERM').pipe(Effect.when(channel.status.pipe(Deferred.isDone, Effect.map(Boolean.not))), Effect.ignore));
    }
    const base = {
        stdout: channel.stdout,
        stderr: channel.stderr,
        stdin: Sink.forEachArray(channel.transmitAll).pipe(Sink.mapEffect(() => channel.eof)),
        write: channel.transmit,
        eof: channel.eof,
        resize: channel.resize,
        signal: channel.signal,
    };
    const status: Effect.Effect<number, SshError | E> = Deferred.await(channel.status);
    if (stdin === undefined || stdin === 'pipe') {
        if (stdin === undefined) {
            yield* Effect.ignore(channel.eof);
        }
        return { ...base, exit: status };
    }
    const stdinFailure = Deferred.makeUnsafe<never, E>();
    yield* stdin.pipe(
        Stream.mapError((error) => ({ error })),
        Stream.runForEachArray(channel.transmitAll),
        Effect.catchTag('SshError', Function.constant(Effect.void)),
        Effect.mapError(({ error }) => error),
        Effect.ensuring(Effect.ignore(channel.eof)),
        Effect.onError((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Deferred.failCause(stdinFailure, cause))),
        Effect.ignore,
        Effect.forkScoped,
    );
    const exit = stdinFailure.pipe(Deferred.await, Effect.raceFirst(status), Effect.tap(stdinFailure.pipe(Deferred.poll, Effect.flatMap(Option.getOrElse(Function.constant(Effect.void))))));
    return { ...base, exit };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mux = {
    scoped: acquireScoped,
    withTimeout,
    readLengthBytes,
    check: Effect.fn('Mux.check')((control: string, subject: string, timeout: Duration.Input = Duration.infinity) =>
        controlReply(control, subject, timeout, mux.request.alive).pipe(
            Effect.filterOrFail(MuxReply.$is('Alive'), (reply) => reject(subject, reply)),
            Effect.map(({ pid }) => Option.some(pid)),
            Effect.catchReason('SshError', 'Unreachable', Function.constant(Effect.succeed(Option.none<number>()))),
        ),
    ),
    terminate: Effect.fn('Mux.terminate')((control: string, subject: string, timeout: Duration.Input = Duration.infinity) =>
        controlReply(control, subject, timeout, mux.request.terminate).pipe(
            Effect.filterOrFail(Predicate.or(MuxReply.$is('Ok'), MuxReply.$is('Closed')), (reply) => reject(subject, reply)),
            Effect.asVoid,
        ),
    ),
    stop: Effect.fn('Mux.stop')((control: string, subject: string, timeout: Duration.Input = Duration.infinity) =>
        controlReply(control, subject, timeout, mux.request.stop).pipe(
            Effect.filterOrFail(MuxReply.$is('Ok'), (reply) => reject(subject, reply)),
            Effect.asVoid,
        ),
    ),
    forward: Effect.fn('Mux.forward')(function* (control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) {
        const reply = yield* controlReply(control, subject, timeout, mux.request.open, encodeForward(forward));
        if (Forward.guards.Remote(forward) && Address.isHostPort(forward.bind) && forward.bind.port === 0) {
            if (!MuxReply.$is('RemotePort')(reply)) {
                return yield* reject(subject, reply);
            }
            const bind = yield* Address.hostPort(forward.bind.host, reply.port).pipe(
                Result.filterOrFail(({ port }) => port > 0, Function.constUndefined),
                Result.mapError(SshError.of({ _tag: 'Protocol', detail: `remote port ${reply.port}` }, subject)),
                Effect.fromResult,
            );
            return Forward.cases.Remote.make({ bind, connect: forward.connect });
        }
        return MuxReply.$is('Ok')(reply) ? forward : yield* reject(subject, reply);
    }),
    cancel: Effect.fn('Mux.cancel')((control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) =>
        controlReply(control, subject, timeout, mux.request.close, encodeForward(forward)).pipe(
            Effect.filterOrFail(MuxReply.$is('Ok'), (reply) => reject(subject, reply)),
            Effect.asVoid,
        ),
    ),
    info: Effect.fn('Mux.info')((control: string, subject: string, name: 'connection' | 'channels', timeout: Duration.Input = Duration.infinity) =>
        controlReply(control, subject, timeout, mux.request.info, [name]).pipe(
            Effect.filterOrFail(MuxReply.$is('ExtInfo'), (reply) => reject(subject, reply)),
            Effect.map(({ message }) => message),
        ),
    ),
    proxy: Effect.fn('Mux.proxy')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        const { reply, rest, pull, rawWriter } = yield* connect(control, subject, timeout, mux.request.proxy);
        if (!MuxReply.$is('Proxy')(reply)) {
            return yield* reject(subject, reply);
        }
        return Socket.make({ reader: makeScopedReader(pull, rest), writer: rawWriter });
    }, acquireScoped),
    exec: Effect.fn('Mux.exec')(function* <E = never, R = never>(control: string, subject: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: SessionOptions<E, R> & { readonly format?: CommandLine.Format | undefined; readonly closeSignal?: boolean | undefined }) {
        const line = yield* Effect.fromResult(CommandLine.join(words, { format: options?.format ?? 'posix' }));
        const channel = yield* configureSession(control, subject, options, 'exec', 'exec', line);
        return yield* buildSessionHandle(channel, options?.stdin, options?.closeSignal);
    }, acquireScoped),
    shell: Effect.fn('Mux.shell')(function* <E = never, R = never>(control: string, subject: string, options?: SessionOptions<E, R>) {
        const channel = yield* configureSession(control, subject, options, 'shell', 'shell');
        return yield* buildSessionHandle(channel, options?.stdin ?? 'pipe');
    }, acquireScoped),
    subsystem: Effect.fn('Mux.subsystem')(function* (control: string, subject: string, name: string, options?: { readonly maxFrame?: number | undefined; readonly timeout?: Duration.Input | undefined }) {
        const channel = yield* configureSession(control, subject, options, 'subsystem', `subsystem ${name}`, name);
        yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
        const pull = yield* Stream.toPull(channel.stdout);
        const pullFrame = yield* Stream.toPull(Stream.unfold(new Uint8Array(), readFrame(pull, subject, options?.maxFrame, 1, name)));
        const nextFrame = Effect.mapBoth(pullFrame, {
            onSuccess: Array.headNonEmpty,
            onFailure: (error) => (Cause.isDone(error) ? SshError.of({ _tag: 'Unreachable', output: `${name} stream closed` }, subject)() : error),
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
        const channel = yield* withTimeout(openChannel(control, subject, kind, fields, true), subject, timeout);
        const write = (chunk: Uint8Array | string | Socket.CloseEvent) => {
            if (!Socket.isCloseEvent(chunk)) {
                return Effect.mapError(channel.transmit(encodeChunk(chunk)), writeSocketError);
            }
            return Effect.mapError(chunk.code > 1000 ? Effect.ensuring(channel.eof, channel.close) : channel.eof, writeSocketError);
        };
        const writeAll = (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.mapError(channel.transmitAll(chunks.map(encodeChunk)), writeSocketError);
        const reader = channel.stdout.pipe(Stream.toPull, Effect.map(Effect.mapError(readSocketError)), Effect.flatMap(makeScopedReader));
        return Socket.make({
            reader,
            writer: Effect.acquireRelease(Effect.succeed({ write, writeAll }), () => Effect.ignore(channel.eof)),
        });
    }, acquireScoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mux };
