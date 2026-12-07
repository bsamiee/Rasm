import { SshReader, SshWriter } from '@peculiar/ssh';
import { Signal } from '@rasm/process/signal';
import { Array, Boolean, Bytes, Cause, Data, Deferred, Duration, Effect, Exit, Function, Match, Number, Option, pipe, Predicate, Queue, Record, Redacted, Ref, Result, Scope, Semaphore, Sink, Stream, String, TxRef } from 'effect';
import { type ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | boolean | string | Uint8Array | { readonly raw: Uint8Array };

interface ChannelState {
    readonly windowBytes: Result.Result<number, SshError>;
    readonly windowDelta: number;
    readonly eofSent: boolean;
    readonly closeSent: boolean;
    readonly remoteClosed: boolean;
    readonly failure: Option.Option<SshError>;
    readonly pendingReplies: readonly Deferred.Deferred<boolean, SshError>[];
}

type ChannelMessage = Data.TaggedEnum<{
    readonly OpenConfirmation: { readonly remote: number; readonly window: number; readonly packet: number };
    readonly OpenFailure: { readonly detail: string };
    readonly WindowAdjust: { readonly bytes: number };
    readonly Data: { readonly bytes: Uint8Array };
    readonly ExtendedData: { readonly dataType: number; readonly bytes: Uint8Array };
    readonly Eof: object;
    readonly Close: object;
    readonly Exit: { readonly status: ChildProcessSpawner.ExitStatus };
    readonly Request: { readonly reply: boolean };
    readonly Reply: { readonly ok: boolean };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ssh = {
    window: 64 * 32 * 1024,
    packet: 32 * 1024,
    stderrType: 1,
    origin: ['127.0.0.1', 65_535] as const,
    message: { open: 90, confirm: 91, fail: 92, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, close: 97, request: 98, success: 99, failure: 100 },
} as const;

const maxUint32 = 0xff_ff_ff_ff;

// --- [MODELS] --------------------------------------------------------------------------

const ChannelMessage = Data.taggedEnum<ChannelMessage>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeField = (writer: SshWriter) =>
    Match.type<Field>().pipe(
        Match.when(Predicate.isNumber, (value) => writer.writeUint32(value)),
        Match.when(Predicate.isBigInt, (value) => writer.writeUint64(value)),
        Match.when(Predicate.isBoolean, (value) => writer.writeUint8(value ? 1 : 0)),
        Match.when(Predicate.isString, (value) => writer.writeString(value)),
        Match.when(Predicate.isUint8Array, (value) => {
            writer.writeUint32(value.length);
            writer.writeBytes(value);
        }),
        Match.when(Predicate.isObject, ({ raw }) => writer.writeBytes(raw)),
        Match.exhaustive,
    );

const packFrame = (prefix: readonly number[], fields: readonly Field[]): Uint8Array => {
    const writer = new SshWriter();
    writer.writeUint32(0);
    prefix.forEach((byte) => writer.writeUint8(byte));
    fields.forEach(writeField(writer));
    const end = writer.getOffset();
    writer.seek(0);
    writer.writeUint32(end - 4);
    writer.seek(end);
    return writer.toUint8Array();
};

const readLengthBytes = (reader: SshReader) => reader.readBytes(reader.readUint32());

const gather = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, need: number, initial: Uint8Array): Effect.Effect<Uint8Array, E> => {
    const collect = (chunks: readonly Uint8Array[], total: number): Effect.Effect<Uint8Array, E> =>
        total >= need
            ? Effect.succeed(chunks.length === 1 && chunks[0] !== undefined ? chunks[0] : Bytes.concat(chunks))
            : Effect.flatMap(pull, (incoming) =>
                  collect(
                      [...chunks, ...incoming],
                      incoming.reduce((acc, chunk) => acc + chunk.length, total),
                  ),
              );
    return initial.length >= need ? Effect.succeed(initial) : collect(initial.length === 0 ? [] : [initial], initial.length);
};

const readFrame = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, subject: string, maxFrame = 256 * 1024, minLength = 0, label?: string) =>
    Effect.fnUntraced(function* (buffer: Uint8Array) {
        const header = yield* gather(pull, 4, buffer);
        const length = new SshReader(header).readUint32();
        yield* Effect.filterOrFail(Effect.succeed(length), Number.between({ minimum: minLength, maximum: maxFrame }), SshError.of({ _tag: 'Protocol', detail: label === undefined ? `frame length ${length}` : `${label} frame length ${length}` }, subject));
        const packet = yield* gather(pull, 4 + length, header);
        return [packet.subarray(4, 4 + length), 4 + length === packet.length ? new Uint8Array() : packet.subarray(4 + length)] as const;
    });

const withTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, subject: string, timeout: Duration.Input) => effect.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, subject)));

const scoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>): Effect.fn.Return<A, E, R | Scope.Scope> {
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

const channelMessages = new Map<number, (reader: SshReader) => ChannelMessage>([
    [ssh.message.confirm, (reader) => ChannelMessage.OpenConfirmation({ remote: reader.readUint32(), window: reader.readUint32(), packet: reader.readUint32() })],
    [
        ssh.message.fail,
        (reader) => {
            const detail = `${reader.readUint32()} ${reader.readString()}`.trim();
            reader.readString();
            return ChannelMessage.OpenFailure({ detail });
        },
    ],
    [ssh.message.windowAdjust, (reader) => ChannelMessage.WindowAdjust({ bytes: reader.readUint32() })],
    [ssh.message.data, (reader) => ChannelMessage.Data({ bytes: readLengthBytes(reader) })],
    [ssh.message.extendedData, (reader) => ChannelMessage.ExtendedData({ dataType: reader.readUint32(), bytes: readLengthBytes(reader) })],
    [ssh.message.eof, () => ChannelMessage.Eof()],
    [ssh.message.close, () => ChannelMessage.Close()],
    [
        ssh.message.request,
        (reader) => {
            const name = reader.readString();
            const wantReply = reader.readUint8() !== 0;
            return Match.value(name).pipe(
                Match.when('exit-status', () => ChannelMessage.Exit({ status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(reader.readUint32()) } })),
                Match.when('exit-signal', () => {
                    const signal = pipe(
                        reader.readString(),
                        String.split('@'),
                        Array.headNonEmpty,
                        Signal.parse,
                        Option.getOrElse((): ChildProcess.Signal => 'SIGTERM'),
                    );
                    reader.readUint8();
                    reader.readString();
                    reader.readString();
                    return ChannelMessage.Exit({ status: { _tag: 'Signaled', signal } });
                }),
                Match.orElse(() => ChannelMessage.Request({ reply: wantReply })),
            );
        },
    ],
    [ssh.message.success, () => ChannelMessage.Reply({ ok: true })],
    [ssh.message.failure, () => ChannelMessage.Reply({ ok: false })],
]);

const decodeChannel = (frame: Uint8Array, subject: string) =>
    Result.gen(function* () {
        const reader = new SshReader(frame);
        const [pad, type, recipient] = yield* Result.try({ try: () => [reader.readUint8(), reader.readUint8(), reader.readUint32()] as const, catch: () => `truncated length ${frame.length}` });
        yield* pad === 0 ? Result.void : Result.fail(`pad ${pad}`);
        const parser = yield* Result.fromNullishOr(channelMessages.get(type), () => `unknown message ${type}`);
        yield* recipient === 0 ? Result.void : Result.fail(`recipient ${recipient}`);
        const parsed = yield* Result.try({ try: () => parser(reader), catch: () => `malformed message ${type}` });
        yield* ChannelMessage.$is('OpenConfirmation')(parsed) && parsed.packet === 0 ? Result.fail('zero max packet size') : Result.void;
        yield* ChannelMessage.$is('Request')(parsed) || reader.remaining() === 0 ? Result.void : Result.fail(`trailing ${reader.remaining()}`);
        return parsed;
    }).pipe(Result.mapError(SshError.of({ _tag: 'Protocol', detail: `message ${frame.subarray(0, 2).join(' ')} length ${frame.length}` }, subject)));

const addWindowBytes = (bytes: number, current: ChannelState): [boolean, ChannelState] => Result.match(current.windowBytes, { onFailure: () => [false, current], onSuccess: (available) => (available + bytes > maxUint32 ? [true, current] : [false, { ...current, windowBytes: Result.succeed(available + bytes) }]) });

const reserveWindow = (state: TxRef.TxRef<ChannelState>, need: number, packet: number) =>
    Effect.tx(
        Effect.gen(function* () {
            const current = yield* TxRef.get(state);
            const available = yield* Effect.fromResult(current.windowBytes);
            const size = Math.min(available, need, packet);
            yield* size === 0 ? Effect.txRetry : TxRef.set(state, { ...current, windowBytes: Result.succeed(available - size) });
            return size;
        }),
    );

const open = Effect.fnUntraced(function* (proxy: { readonly rest: Uint8Array; readonly pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>; readonly writer: Effect.Success<Socket.Socket['writer']> }, subject: string, kind: string, fields: readonly Field[], ignoreExtended?: boolean) {
    const unreachable = SshError.of({ _tag: 'Unreachable' }, subject);
    const { rest, pull, writer } = proxy;
    const confirmOpen = Deferred.makeUnsafe<{ readonly remote: number; readonly packet: number }, SshError>();
    const status = Deferred.makeUnsafe<ChildProcessSpawner.ExitStatus, SshError>();
    const state = TxRef.makeUnsafe<ChannelState>({ windowBytes: Result.succeed(0), windowDelta: 0, eofSent: false, closeSent: false, remoteClosed: false, failure: Option.none(), pendingReplies: [] });
    const [requestLock, writeLock, frameLock] = [Semaphore.makeUnsafe(1), Semaphore.makeUnsafe(1), Semaphore.makeUnsafe(1)];
    const [data, extended] = yield* Effect.all([Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>()]);
    const send = (type: number, ...body: readonly Field[]) => Effect.mapError(writer.write(packFrame([0, type], body)), unreachable);
    const sendChannel = (type: number, ...body: readonly Field[]) =>
        TxRef.get(state).pipe(
            Effect.flatMap(({ closeSent }) => (closeSent ? SshError.of({ _tag: 'Protocol', detail: 'channel closed' }, subject)() : send(type, ...body))),
            frameLock.withPermit,
        );
    const failChannel = (error: SshError) =>
        TxRef.modify(state, (current): [readonly Deferred.Deferred<boolean, SshError>[], ChannelState] => [current.pendingReplies, { ...current, windowBytes: Result.fail(error), failure: Option.orElseSome(current.failure, Function.constant(error)), pendingReplies: [] }]).pipe(
            Effect.flatMap((waiters) => Effect.all([Deferred.fail(confirmOpen, error), Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), Effect.forEach(waiters, Deferred.fail(error), { discard: true })], { discard: true })),
        );
    const closeOutputs = Effect.all([TxRef.update(state, (current) => ({ ...current, remoteClosed: true })), Queue.end(data), Queue.end(extended)], { discard: true });
    const sendCloseFor = (remote: number) =>
        TxRef.modify(state, (current): [boolean, ChannelState] => (current.closeSent ? [false, current] : [true, { ...current, closeSent: true }])).pipe(
            Effect.flatMap((shouldSend) => (shouldSend ? Effect.ignore(send(ssh.message.close, remote)) : Effect.void)),
            Effect.uninterruptible,
            frameLock.withPermit,
        );
    const closeRemote = ({ remote }: { readonly remote: number }) => sendCloseFor(remote);
    const requireOpen = confirmOpen.pipe(Deferred.poll, Effect.flatMap(Option.getOrElse(() => SshError.of({ _tag: 'Protocol', detail: 'message before open' }, subject)())));
    const creditBytes = (remote: number, length: number) =>
        TxRef.modify(state, (current): [number, ChannelState] => {
            const next = current.windowDelta + length;
            const adjusted: [number, ChannelState] = next >= ssh.window / 2 ? [next, { ...current, windowDelta: 0 }] : [0, { ...current, windowDelta: next }];
            return current.remoteClosed ? [0, current] : adjusted;
        }).pipe(
            Effect.flatMap((due) => (due > 0 ? Effect.ignore(sendChannel(ssh.message.windowAdjust, remote, due)) : Effect.void)),
            Effect.uninterruptible,
        );
    const dispatch = ChannelMessage.$match({
        OpenConfirmation: ({ remote, window, packet }) =>
            Effect.suspend(() =>
                Deferred.isDoneUnsafe(confirmOpen) ? SshError.of({ _tag: 'Protocol', detail: 'duplicate open confirmation' }, subject)() : TxRef.update(state, (current) => ({ ...current, windowBytes: Result.succeed(window) })).pipe(Effect.andThen(Deferred.succeed(confirmOpen, { remote, packet })), Effect.asVoid),
            ),
        OpenFailure: ({ detail }) => Deferred.fail(confirmOpen, SshError.of({ _tag: 'Refused', detail }, subject)()).pipe(Effect.flatMap((failed) => (failed ? Effect.void : failChannel(SshError.of({ _tag: 'Protocol', detail: `unexpected open failure: ${detail}` }, subject)())))),
        WindowAdjust: ({ bytes }) =>
            Effect.andThen(
                requireOpen,
                TxRef.modify(state, (current) => addWindowBytes(bytes, current)),
            ).pipe(
                Effect.filterOrFail(Boolean.not, () => SshError.of({ _tag: 'Protocol', detail: 'window overflow' }, subject)()),
                Effect.asVoid,
            ),
        Data: ({ bytes }) => Effect.andThen(requireOpen, Queue.offer(data, bytes)).pipe(Effect.asVoid),
        ExtendedData: ({ dataType, bytes }) => Effect.flatMap(requireOpen, ({ remote }) => (ignoreExtended !== true && dataType === ssh.stderrType ? Queue.offer(extended, bytes).pipe(Effect.asVoid) : creditBytes(remote, bytes.length))),
        Eof: () => Effect.andThen(requireOpen, closeOutputs),
        Close: Effect.fnUntraced(function* () {
            const opened = yield* Deferred.poll(confirmOpen);
            yield* closeOutputs;
            yield* opened.pipe(Option.map(Effect.flatMap(closeRemote)), Option.map(Effect.ignore), Effect.transposeOption);
            yield* failChannel(SshError.of({ _tag: 'Protocol', detail: 'close' }, subject)());
        }),
        Exit: (message) => Effect.andThen(requireOpen, Deferred.succeed(status, message.status)).pipe(Effect.asVoid),
        Request: ({ reply: wantReply }) => Effect.flatMap(requireOpen, ({ remote }) => (wantReply ? Effect.ignore(sendChannel(ssh.message.failure, remote)) : Effect.void)),
        Reply: ({ ok }) =>
            Effect.andThen(
                requireOpen,
                TxRef.modify(state, (current): [Option.Option<Deferred.Deferred<boolean, SshError>>, ChannelState] => (current.pendingReplies.length === 0 ? [Option.none(), current] : [Option.fromUndefinedOr(current.pendingReplies[0]), { ...current, pendingReplies: current.pendingReplies.slice(1) }])),
            ).pipe(Effect.flatMap(Option.match({ onNone: () => SshError.of({ _tag: 'Protocol', detail: 'unexpected reply' }, subject)(), onSome: (waiter) => Deferred.succeed(waiter, ok).pipe(Effect.asVoid) }))),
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
    const abortMidFrame = () => Effect.andThen(sendClose, failChannel(SshError.of({ _tag: 'Protocol', detail: 'interrupted mid-frame' }, subject)()));
    const transmitFrom = (bytes: Uint8Array, offset: number): Effect.Effect<void, SshError> => {
        const sendNext = Effect.uninterruptibleMask((restore) => Effect.tap(restore(reserveWindow(state, bytes.length - offset, packet)), (size) => sendChannel(ssh.message.data, remote, bytes.subarray(offset, offset + size))));
        return offset >= bytes.length ? Effect.void : Effect.flatMap(offset > 0 ? Effect.onInterrupt(sendNext, abortMidFrame) : sendNext, (size) => transmitFrom(bytes, offset + size));
    };
    const transmitChunk = (bytes: Uint8Array) =>
        TxRef.get(state).pipe(
            Effect.filterOrFail(({ eofSent }) => !eofSent, SshError.of({ _tag: 'Protocol', detail: 'write after eof' }, subject)),
            Effect.andThen(transmitFrom(bytes, 0)),
        );
    const eof = TxRef.modify(state, (current): [boolean, ChannelState] => (current.closeSent || current.eofSent ? [false, current] : [true, { ...current, eofSent: true }])).pipe(
        Effect.flatMap((shouldSend) => (shouldSend ? send(ssh.message.eof, remote) : Effect.void)),
        Effect.uninterruptible,
        frameLock.withPermit,
        writeLock.withPermit,
    );
    const queueRequest = (name: string, replyWaiter: Deferred.Deferred<boolean, SshError>, body: readonly Field[]) =>
        TxRef.modify(state, (current): [Option.Option<SshError>, ChannelState] =>
            Option.match(current.failure, {
                onSome: (failure): [Option.Option<SshError>, ChannelState] => [Option.some(failure), current],
                onNone: (): [Option.Option<SshError>, ChannelState] => (current.closeSent ? [Option.some(SshError.of({ _tag: 'Protocol', detail: 'channel closed' }, subject)()), current] : [Option.none<SshError>(), { ...current, pendingReplies: [...current.pendingReplies, replyWaiter] }]),
            }),
        ).pipe(
            Effect.flatMap(Option.match({ onNone: () => send(ssh.message.request, remote, name, true, ...body), onSome: Effect.fail })),
            Effect.onError(Function.constant(TxRef.update(state, (current) => ({ ...current, pendingReplies: current.pendingReplies.filter((entry) => entry !== replyWaiter) })))),
            frameLock.withPermit,
        );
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
    function* (
        proxy: Effect.Effect<Parameters<typeof open>[0], SshError, Scope.Scope>,
        subject: string,
        options:
            | {
                  readonly env?: ChildProcess.CommandOptions['env'];
                  readonly pty?: { readonly term?: string | undefined; readonly cols?: number | undefined; readonly rows?: number | undefined; readonly widthPx?: number | undefined; readonly heightPx?: number | undefined; readonly modes?: Uint8Array | undefined } | undefined;
                  readonly timeout?: Duration.Input | undefined;
              }
            | undefined,
        name: string,
        detail: string,
        ...body: readonly Field[]
    ) {
        const session = yield* open(yield* proxy, subject, 'session', []);
        const envRequests = Record.collect(Record.filter(options?.env ?? {}, Predicate.isNotUndefined), (key, value) => session.requestReply('env', `env ${key}`, key, Predicate.isString(value) ? value : Redacted.value(value)));
        yield* Effect.all(envRequests, { discard: true });
        yield* Option.fromUndefinedOr(options?.pty).pipe(
            Option.match({
                onNone: Function.constant(Effect.void),
                onSome: ({ term = 'xterm-256color', cols = 80, rows = 24, widthPx = 0, heightPx = 0, modes = Uint8Array.of(0) }) => session.requestReply('pty-req', 'pty-req', term, cols, rows, widthPx, heightPx, modes),
            }),
        );
        yield* session.requestReply(name, detail, ...body);
        return session;
    },
    (effect, _proxy, subject, options) => withTimeout(effect, subject, options?.timeout ?? Duration.infinity),
);

const buildSessionHandle = Effect.fnUntraced(function* <E, R>(channel: Effect.Success<ReturnType<typeof open>>, stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R>, closeSignal = true) {
    yield* Effect.addFinalizer(() => channel.signal('TERM').pipe(Effect.when(channel.status.pipe(Deferred.isDone, Effect.map(Boolean.not))), Effect.ignore)).pipe(Effect.when(Effect.succeed(closeSignal)));
    const base = {
        stdout: channel.stdout,
        stderr: channel.stderr,
        stdin: Sink.forEachArray(channel.transmitAll).pipe(Sink.mapEffect(() => channel.eof)),
        write: channel.transmit,
        eof: channel.eof,
        resize: channel.resize,
        signal: channel.signal,
    };
    const status: Effect.Effect<ChildProcessSpawner.ExitStatus, SshError | E> = Deferred.await(channel.status);
    const pipeStdin = Effect.fnUntraced(function* (input: Stream.Stream<Uint8Array, E, R>) {
        const stdinFailure = Deferred.makeUnsafe<never, E>();
        yield* input.pipe(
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
    return yield* Match.value(stdin).pipe(
        Match.when(Predicate.isUndefined, () => Effect.ignore(channel.eof).pipe(Effect.as({ ...base, exit: status }))),
        Match.when(Predicate.isString, () => Effect.succeed({ ...base, exit: status })),
        Match.orElse(pipeStdin),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Channel = {
    origin: ssh.origin,
    packFrame,
    readLengthBytes,
    readFrame,
    withTimeout,
    scoped,
    makeScopedReader,
    open,
    configureSession,
    buildSessionHandle,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Channel };
