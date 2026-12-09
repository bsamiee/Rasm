import { makeNet } from '@effect/platform-node/NodeSocket';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Signal } from '@rasm/process/posix/signal';
import { Array, Boolean, Bytes, Cause, Data, Deferred, type Duration, Effect, Exit, Filter, Function, Match, Number, Option, pipe, PlatformError, Predicate, Queue, Record, Redacted, Result, Scope, Semaphore, Sink, Stream, String, Struct, TxRef } from 'effect';
import { Host, type NetAddress } from 'effect/net';
import { type ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/errors';
import { Forward } from '#/forward';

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

type SessionOptions<E, R> = {
    readonly env?: ChildProcess.CommandOptions['env'];
    readonly pty?: { readonly term?: string | undefined; readonly cols?: number | undefined; readonly rows?: number | undefined; readonly widthPx?: number | undefined; readonly heightPx?: number | undefined; readonly modes?: Uint8Array | undefined } | undefined;
    readonly stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R> | undefined;
    readonly closeSignal?: boolean | undefined;
};

type MuxReply = Data.TaggedEnum<{
    readonly Ok: object;
    readonly Refused: { readonly detail: string };
    readonly Alive: { readonly pid: number };
    readonly RemotePort: { readonly port: number };
    readonly ExtInfo: { readonly message: string };
    readonly Proxy: object;
    readonly Closed: object;
}>;

type ChannelMessage = Data.TaggedEnum<{
    readonly OpenConfirmation: { readonly remote: number; readonly window: number; readonly packet: number };
    readonly OpenFailure: { readonly detail: string };
    readonly WindowAdjust: { readonly bytes: number };
    readonly Data: { readonly bytes: Uint8Array };
    readonly ExtendedData: { readonly dataType: number; readonly bytes: Uint8Array };
    readonly Eof: object;
    readonly Close: object;
    readonly Exit: { readonly status: ChildProcessSpawner.ExitStatus };
    readonly Request: { readonly wantReply: boolean };
    readonly Reply: { readonly ok: boolean };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const wire = {
    version: 4,
    id: 0,
    streamlocal: 0xff_ff_ff_fe,
    forward: { Local: 1, Remote: 2, Dynamic: 3 },
    request: { hello: 0x00_00_00_01, alive: 0x10_00_00_04, terminate: 0x10_00_00_05, open: 0x10_00_00_06, close: 0x10_00_00_07, stop: 0x10_00_00_09, proxy: 0x10_00_00_0f, info: 0x20_00_00_01 },
    reply: { ok: 0x80_00_00_01, denied: 0x80_00_00_02, failure: 0x80_00_00_03, alive: 0x80_00_00_05, remotePort: 0x80_00_00_07, proxy: 0x80_00_00_0f, extInfo: 0x90_00_00_01 },
    window: 64 * 32 * 1024,
    packet: 32 * 1024,
    stderr: 1,
    message: { open: 90, confirm: 91, fail: 92, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, close: 97, request: 98, success: 99, failure: 100 },
} as const;
const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const MuxReply = Data.taggedEnum<MuxReply>();
const ChannelMessage = Data.taggedEnum<ChannelMessage>();

// --- [SERVICES] ------------------------------------------------------------------------

class Mux extends Data.Class<{ readonly control: string; readonly subject: string; readonly timeout: Duration.Input }> {
    // --- [SCOPE]

    static readonly scoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>): Effect.fn.Return<A, E, R | Scope.Scope> {
        const scope = Scope.forkUnsafe(yield* Effect.scope);
        return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
    });

    static readonly toPlatformError = (
        error: SshError,
        options: {
            readonly module: string;
            readonly method: string;
            readonly pathOrDescriptor?: string | number | undefined;
            readonly onSftp?: ((code: number) => PlatformError.PlatformError) | undefined;
        },
    ): PlatformError.PlatformError => {
        const system = (_tag: PlatformError.SystemErrorTag) =>
            PlatformError.systemError({
                _tag,
                module: options.module,
                method: options.method,
                description: error.message,
                ...(options.pathOrDescriptor === undefined ? {} : { pathOrDescriptor: options.pathOrDescriptor }),
                cause: error,
            });
        return SshError.fields.reason.match(error.reason, {
            Unreachable: () => system(unreachableSystemTag(error.cause)),
            Refused: () => system('PermissionDenied'),
            Protocol: () => system('InvalidData'),
            Sftp: ({ code }) => options.onSftp?.(code) ?? system('Unknown'),
        });
    };

    // --- [WIRE]

    private readonly within = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.timeoutOrElse(effect, { duration: this.timeout, orElse: SshError.from({ _tag: 'Unreachable' }, this.subject) });

    private readonly reject = (reply: MuxReply) =>
        Match.value(reply).pipe(
            Match.tags({
                Refused: ({ detail }) => SshError.of({ _tag: 'Refused', detail }, this.subject),
                Closed: () => SshError.of({ _tag: 'Unreachable' }, this.subject),
            }),
            Match.orElse(({ _tag }) => SshError.of({ _tag: 'Protocol', detail: `reply ${_tag}` }, this.subject)),
        );

    private readonly frames = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, bounds?: { readonly minimum: number; readonly maximum: number }, label = 'frame') =>
        Effect.fnUntraced({ self: this }, function* (this: Mux, buffer: Uint8Array) {
            const header = yield* gather(pull, 4, buffer);
            const length = new SshReader(header).readUint32();
            yield* Effect.filterOrFail(Effect.succeed(length), Number.between(bounds ?? { minimum: 0, maximum: 256 * 1024 }), SshError.from({ _tag: 'Protocol', detail: `${label} length ${length}` }, this.subject));
            const packet = yield* gather(pull, 4 + length, header);
            return [packet.subarray(4, 4 + length), 4 + length === packet.length ? new Uint8Array() : packet.subarray(4 + length)] as const;
        });

    private readonly connect = Effect.fnUntraced(
        { self: this },
        function* (this: Mux, type: number, body: readonly Field[]) {
            const protocol = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, this.subject);
            yield* Effect.annotateCurrentSpan({ [ATTR_SERVER_ADDRESS]: this.subject, [ATTR_NETWORK_TRANSPORT]: 'unix' });
            const socket = yield* makeNet({ path: this.control });
            const pull = yield* Socket.readerBytes(socket);
            const writer = yield* socket.writer;
            const readFrame = this.frames(pull);
            yield* writer.write(packFrame([], [wire.request.hello, wire.version]));
            const [hello, buffer] = yield* readFrame(new Uint8Array());
            const greeting = new SshReader(hello);
            yield* Effect.try({ try: (): readonly [number, number] => [greeting.readUint32(), greeting.readUint32()], catch: () => protocol(`hello length ${hello.length}`) }).pipe(
                Effect.filterOrFail(
                    ([code, version]) => code === wire.request.hello && version === wire.version,
                    ([code, version]) => protocol(`hello 0x${code.toString(16).padStart(8, '0')} version ${version}`),
                ),
            );
            yield* writer.write(packFrame([], [type, wire.id, ...body]));
            const [reply, rest] = yield* readFrame(buffer).pipe(
                Effect.flatMap(([frame, tail]) =>
                    Result.gen(function* () {
                        const reader = new SshReader(frame);
                        const [code, id] = yield* Result.try({ try: (): readonly [number, number] => [reader.readUint32(), reader.readUint32()], catch: () => `reply length ${frame.length}` });
                        const label = `reply 0x${code.toString(16).padStart(8, '0')}`;
                        const parse = yield* Result.fromNullishOr(muxReplies.get(code), () => label);
                        yield* id === wire.id ? Result.void : Result.fail(`${label} id ${id}`);
                        const parsed = yield* Result.try({ try: () => parse(reader), catch: () => `${label} length ${frame.length}` });
                        yield* reader.remaining() === 0 ? Result.void : Result.fail(`${label} length ${frame.length}`);
                        yield* MuxReply.$is('Proxy')(parsed) || tail.length === 0 ? Result.void : Result.fail(`${label} trailing ${tail.length}`);
                        return [parsed, tail] as const;
                    }).pipe(Result.mapError(protocol), Effect.fromResult),
                ),
                Effect.catchReason('SocketError', 'SocketCloseError', () => Effect.succeed([MuxReply.Closed(), new Uint8Array()] as const)),
            );
            return { reply, rest, pull, writer, socket };
        },
        (effect) => Effect.catchTag(effect, 'SocketError', SshError.from({ _tag: 'Unreachable' }, this.subject)),
    );

    private readonly request = <R extends MuxReply>(guard: Predicate.Refinement<MuxReply, R>, type: number, body: readonly Field[] = []) => this.connect(type, body).pipe(this.within, Effect.map(Struct.get('reply')), Effect.scoped, Effect.filterOrFail(guard, this.reject));

    private readonly channel = Effect.fnUntraced(
        { self: this },
        function* (this: Mux, kind: string, fields: readonly Field[], requests: readonly { readonly name: string; readonly detail: string; readonly body: readonly Field[] }[] = []) {
            const unreachable = SshError.from({ _tag: 'Unreachable' }, this.subject);
            const protocol = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, this.subject);
            const { rest, pull, writer } = yield* this.proxy();
            const confirmOpen = Deferred.makeUnsafe<{ readonly remote: number; readonly packet: number }, SshError>();
            const status = Deferred.makeUnsafe<ChildProcessSpawner.ExitStatus, SshError>();
            const state = TxRef.makeUnsafe<ChannelState>({ windowBytes: Result.succeed(0), windowDelta: 0, eofSent: false, closeSent: false, remoteClosed: false, failure: Option.none(), pendingReplies: [] });
            const [requestLock, writeLock, frameLock] = [Semaphore.makeUnsafe(1), Semaphore.makeUnsafe(1), Semaphore.makeUnsafe(1)];
            const [data, extended] = yield* Effect.all([Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>()]);
            const send = (type: number, ...body: readonly Field[]) => Effect.mapError(writer.write(packFrame([0, type], body)), unreachable);
            const sendChannel = (type: number, ...body: readonly Field[]) =>
                TxRef.get(state).pipe(
                    Effect.flatMap(({ closeSent }) => (closeSent ? protocol('channel closed') : send(type, ...body))),
                    frameLock.withPermit,
                );
            const failChannel = (error: SshError) =>
                TxRef.modify(state, (current): [readonly Deferred.Deferred<boolean, SshError>[], ChannelState] => [current.pendingReplies, { ...current, windowBytes: Result.fail(error), failure: Option.orElseSome(current.failure, Function.constant(error)), pendingReplies: [] }]).pipe(
                    Effect.flatMap((waiters) => Effect.all([Deferred.fail(confirmOpen, error), Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), Effect.forEach(waiters, Deferred.fail(error), { discard: true })], { discard: true })),
                );
            const closeOutputs = Effect.all([TxRef.update(state, (current) => ({ ...current, remoteClosed: true })), Queue.end(data), Queue.end(extended)], { discard: true });
            const sendClose = (remote: number) => Effect.ignore(send(wire.message.close, remote)).pipe(Effect.when(TxRef.modify(state, (current): [boolean, ChannelState] => (current.closeSent ? [false, current] : [true, { ...current, closeSent: true }]))), Effect.uninterruptible, frameLock.withPermit);
            const requireOpen = confirmOpen.pipe(Deferred.poll, Effect.flatMap(Option.getOrElse(() => protocol('message before open'))));
            const creditBytes = (remote: number, length: number) =>
                TxRef.modify(state, (current): [number, ChannelState] => {
                    const next = current.windowDelta + length;
                    const adjusted: [number, ChannelState] = next >= wire.window / 2 ? [next, { ...current, windowDelta: 0 }] : [0, { ...current, windowDelta: next }];
                    return current.remoteClosed ? [0, current] : adjusted;
                }).pipe(
                    Effect.flatMap((due) => sendChannel(wire.message.windowAdjust, remote, due).pipe(Effect.ignore, Effect.when(Effect.succeed(due > 0)))),
                    Effect.uninterruptible,
                );
            yield* Stream.unfold(rest, this.frames(pull)).pipe(
                Stream.mapEffect((frame) =>
                    Result.gen(function* () {
                        const reader = new SshReader(frame);
                        const [pad, type, recipient] = yield* Result.try({ try: (): readonly [number, number, number] => [reader.readUint8(), reader.readUint8(), reader.readUint32()], catch: () => `truncated length ${frame.length}` });
                        yield* pad === 0 ? Result.void : Result.fail(`pad ${pad}`);
                        const parse = yield* Result.fromNullishOr(channelMessages.get(type), () => `unknown message ${type}`);
                        yield* recipient === 0 ? Result.void : Result.fail(`recipient ${recipient}`);
                        const parsed = yield* Result.try({ try: () => parse(reader), catch: () => `malformed message ${type}` });
                        yield* ChannelMessage.$is('OpenConfirmation')(parsed) && parsed.packet === 0 ? Result.fail('zero max packet size') : Result.void;
                        yield* ChannelMessage.$is('Request')(parsed) || reader.remaining() === 0 ? Result.void : Result.fail(`trailing ${reader.remaining()}`);
                        return parsed;
                    }).pipe(Result.mapError(SshError.from({ _tag: 'Protocol', detail: `message ${frame.subarray(0, 2).join(' ')} length ${frame.length}` }, this.subject)), Effect.fromResult),
                ),
                Stream.takeUntil(Predicate.or(ChannelMessage.$is('Close'), ChannelMessage.$is('OpenFailure'))),
                Stream.runForEach(
                    ChannelMessage.$match({
                        OpenConfirmation: ({ remote, window, packet }) =>
                            Effect.suspend(() => (Deferred.isDoneUnsafe(confirmOpen) ? protocol('duplicate open confirmation') : TxRef.update(state, (current) => ({ ...current, windowBytes: Result.succeed(window) })).pipe(Effect.andThen(Deferred.succeed(confirmOpen, { remote, packet })), Effect.asVoid))),
                        OpenFailure: ({ detail }) => Deferred.fail(confirmOpen, SshError.of({ _tag: 'Refused', detail }, this.subject)).pipe(Effect.flatMap((failed) => failChannel(protocol(`unexpected open failure: ${detail}`)).pipe(Effect.when(Effect.succeed(!failed))))),
                        WindowAdjust: ({ bytes }) =>
                            Effect.andThen(
                                requireOpen,
                                TxRef.modify(state, (current): [boolean, ChannelState] => Result.match(current.windowBytes, { onFailure: () => [false, current], onSuccess: (available) => (available + bytes > 0xff_ff_ff_ff ? [true, current] : [false, { ...current, windowBytes: Result.succeed(available + bytes) }]) })),
                            ).pipe(
                                Effect.filterOrFail(Boolean.not, () => protocol('window overflow')),
                                Effect.asVoid,
                            ),
                        Data: ({ bytes }) => Effect.andThen(requireOpen, Queue.offer(data, bytes)).pipe(Effect.asVoid),
                        ExtendedData: ({ dataType, bytes }) => Effect.flatMap(requireOpen, ({ remote }) => (dataType === wire.stderr ? Queue.offer(extended, bytes).pipe(Effect.asVoid) : creditBytes(remote, bytes.length))),
                        Eof: () => Effect.andThen(requireOpen, closeOutputs),
                        Close: Effect.fnUntraced(function* () {
                            const opened = yield* Deferred.poll(confirmOpen);
                            yield* closeOutputs;
                            yield* opened.pipe(Option.map(Effect.flatMap(({ remote }) => sendClose(remote))), Option.map(Effect.ignore), Effect.transposeOption);
                            yield* failChannel(protocol('close'));
                        }),
                        Exit: (message) => Effect.andThen(requireOpen, Deferred.succeed(status, message.status)).pipe(Effect.asVoid),
                        Request: ({ wantReply }) => Effect.flatMap(requireOpen, ({ remote }) => sendChannel(wire.message.failure, remote).pipe(Effect.ignore, Effect.when(Effect.succeed(wantReply)))),
                        Reply: ({ ok }) =>
                            Effect.andThen(
                                requireOpen,
                                TxRef.modify(state, (current): [Option.Option<Deferred.Deferred<boolean, SshError>>, ChannelState] => [Array.head(current.pendingReplies), { ...current, pendingReplies: Array.drop(current.pendingReplies, 1) }]),
                            ).pipe(Effect.flatMap(Option.match({ onNone: () => protocol('unexpected reply'), onSome: (waiter) => Deferred.succeed(waiter, ok).pipe(Effect.asVoid) }))),
                    }),
                ),
                Effect.catch((error) => failChannel(Socket.isSocketError(error) ? unreachable(error) : error)),
                Effect.tapDefect(() => failChannel(unreachable())),
                Effect.tapCause(Effect.logError),
                Effect.forkScoped,
            );
            yield* send(wire.message.open, kind, 0, wire.window, wire.packet, ...fields);
            const { remote, packet } = yield* Deferred.await(confirmOpen);
            yield* Effect.addFinalizer(() => sendClose(remote));
            const transmitFrom = (bytes: Uint8Array, offset: number): Effect.Effect<void, SshError> =>
                Effect.uninterruptibleMask((restore) =>
                    Effect.tap(
                        restore(
                            Effect.tx(
                                Effect.gen(function* () {
                                    const current = yield* TxRef.get(state);
                                    const available = yield* Effect.fromResult(current.windowBytes);
                                    const size = Math.min(available, bytes.length - offset, packet);
                                    yield* size === 0 ? Effect.txRetry : TxRef.set(state, { ...current, windowBytes: Result.succeed(available - size) });
                                    return size;
                                }),
                            ),
                        ),
                        (size) => sendChannel(wire.message.data, remote, bytes.subarray(offset, offset + size)),
                    ),
                ).pipe(
                    offset > 0 ? Effect.onInterrupt(() => Effect.andThen(sendClose(remote), failChannel(protocol('interrupted mid-frame')))) : Function.identity,
                    Effect.flatMap((size) => transmitFrom(bytes, offset + size)),
                    Effect.when(Effect.succeed(offset < bytes.length)),
                    Effect.asVoid,
                );
            const transmitChunk = (bytes: Uint8Array) =>
                TxRef.get(state).pipe(
                    Effect.filterOrFail(
                        ({ eofSent }) => !eofSent,
                        () => protocol('write after eof'),
                    ),
                    Effect.andThen(transmitFrom(bytes, 0)),
                );
            yield* Effect.forEach(
                requests,
                ({ name, detail, body }) => {
                    const waiter = Deferred.makeUnsafe<boolean, SshError>();
                    const queued = TxRef.modify(state, (current): [Option.Option<SshError>, ChannelState] =>
                        Option.match(current.failure, {
                            onSome: (failure): [Option.Option<SshError>, ChannelState] => [Option.some(failure), current],
                            onNone: (): [Option.Option<SshError>, ChannelState] => (current.closeSent ? [Option.some(protocol('channel closed')), current] : [Option.none<SshError>(), { ...current, pendingReplies: [...current.pendingReplies, waiter] }]),
                        }),
                    ).pipe(
                        Effect.flatMap(Option.match({ onNone: () => send(wire.message.request, remote, name, true, ...body), onSome: Effect.fail })),
                        Effect.onError(Function.constant(TxRef.update(state, (current) => ({ ...current, pendingReplies: current.pendingReplies.filter((entry) => entry !== waiter) })))),
                        frameLock.withPermit,
                    );
                    return requestLock.withPermit(Effect.uninterruptibleMask((restore) => queued.pipe(Effect.andThen(restore(Deferred.await(waiter)))))).pipe(Effect.filterOrFail(Function.identity, () => SshError.of({ _tag: 'Refused', detail }, this.subject)));
                },
                { discard: true },
            );
            return {
                transmit: (bytes: Uint8Array) => writeLock.withPermit(transmitChunk(bytes)),
                transmitAll: (chunks: readonly Uint8Array[]) => writeLock.withPermit(Effect.forEach(chunks, transmitChunk, { discard: true })),
                status,
                eof: Effect.when(
                    send(wire.message.eof, remote),
                    TxRef.modify(state, (current): [boolean, ChannelState] => (current.closeSent || current.eofSent ? [false, current] : [true, { ...current, eofSent: true }])),
                ).pipe(Effect.asVoid, Effect.uninterruptible, frameLock.withPermit, writeLock.withPermit),
                close: Effect.asVoid(sendClose(remote)),
                request: (name: string, ...body: readonly Field[]) => sendChannel(wire.message.request, remote, name, false, ...body),
                stdout: Stream.tap(Stream.fromQueue(data), ({ length }) => creditBytes(remote, length)),
                stderr: Stream.tap(Stream.fromQueue(extended), ({ length }) => creditBytes(remote, length)),
            };
        },
        (effect) => this.within(effect),
    );

    private readonly session = <E, R>(request: { readonly name: string; readonly detail: string; readonly body: readonly Field[] }, options?: SessionOptions<E, R>) =>
        Effect.gen({ self: this }, function* () {
            const channel = yield* this.channel(
                'session',
                [],
                [
                    ...Record.collect(Record.filter(options?.env ?? {}, Predicate.isNotUndefined), (key, value) => ({ name: 'env', detail: `env ${key}`, body: [key, Predicate.isString(value) ? value : Redacted.value(value)] })),
                    ...Option.fromUndefinedOr(options?.pty).pipe(
                        Option.map((pty) => ({ name: 'pty-req', detail: 'pty-req', body: [pty.term ?? 'xterm-256color', ...dimensions(pty), pty.modes ?? Uint8Array.of(0)] })),
                        Option.toArray,
                    ),
                    request,
                ],
            );
            const base = {
                stdout: channel.stdout,
                stderr: channel.stderr,
                stdin: Sink.forEachArray(channel.transmitAll).pipe(Sink.mapEffect(() => channel.eof)),
                write: channel.transmit,
                eof: channel.eof,
                resize: (pty: NonNullable<SessionOptions<E, R>['pty']>) => channel.request('window-change', ...dimensions(pty)),
                signal: (signal: ChildProcess.Signal) => channel.request('signal', signal.replace(/^SIG/u, '')),
            };
            yield* Effect.when(
                Effect.addFinalizer(() => base.signal('SIGTERM').pipe(Effect.when(channel.status.pipe(Deferred.isDone, Effect.map(Boolean.not))), Effect.ignore)),
                Effect.succeed(options?.closeSignal !== false),
            );
            const status: Effect.Effect<ChildProcessSpawner.ExitStatus, SshError | E> = Deferred.await(channel.status);
            return yield* Match.value(options?.stdin).pipe(
                Match.when(Predicate.isUndefined, () => Effect.ignore(channel.eof).pipe(Effect.as({ ...base, exit: status }))),
                Match.when(Predicate.isString, () => Effect.succeed({ ...base, exit: status })),
                Match.orElse(
                    Effect.fnUntraced(function* (input: Stream.Stream<Uint8Array, E, R>) {
                        const stdinFailure = Deferred.makeUnsafe<never, E>();
                        yield* input.pipe(
                            Stream.mapError((error) => ({ error })),
                            Stream.runForEachArray(channel.transmitAll),
                            Effect.catchTag('SshError', Function.constant(Effect.void)),
                            Effect.mapError(Struct.get('error')),
                            Effect.ensuring(Effect.ignore(channel.eof)),
                            Effect.onError((cause) => Deferred.failCause(stdinFailure, cause).pipe(Effect.when(Effect.succeed(!Cause.hasInterruptsOnly(cause))))),
                            Effect.ignore,
                            Effect.forkScoped,
                        );
                        return { ...base, exit: stdinFailure.pipe(Deferred.await, Effect.raceFirst(status), Effect.tap(stdinFailure.pipe(Deferred.poll, Effect.flatMap(Effect.transposeOption)))) };
                    }),
                ),
            );
        });

    // --- [CONTROL]

    readonly check = Effect.fn('Mux.check')(() =>
        this.request(MuxReply.$is('Alive'), wire.request.alive).pipe(
            Effect.map(({ pid }) => Option.some(pid)),
            Effect.catchReason('SshError', 'Unreachable', Function.constant(Effect.succeed(Option.none<number>()))),
        ),
    );
    readonly terminate = Effect.fn('Mux.terminate')(() => Effect.asVoid(this.request(Predicate.or(MuxReply.$is('Ok'), MuxReply.$is('Closed')), wire.request.terminate)));
    readonly stop = Effect.fn('Mux.stop')(() => Effect.asVoid(this.request(MuxReply.$is('Ok'), wire.request.stop)));
    readonly info = Effect.fn('Mux.info')((name: 'connection' | 'channels') => Effect.map(this.request(MuxReply.$is('ExtInfo'), wire.request.info, [name]), Struct.get('message')));
    readonly cancel = Effect.fn('Mux.cancel')((forward: Forward) => Effect.asVoid(this.request(MuxReply.$is('Ok'), wire.request.close, encodeForward(forward))));
    readonly forward = Effect.fn('Mux.forward')({ self: this }, function* (this: Mux, forward: Forward) {
        const reply = yield* this.request(Predicate.or(MuxReply.$is('Ok'), MuxReply.$is('RemotePort')), wire.request.open, encodeForward(forward));
        return yield* Match.value({ forward, reply }).pipe(
            Match.when({ forward: { _tag: 'Remote', bind: { _tag: 'HostPort', port: 0 } }, reply: { _tag: 'RemotePort' } }, (allocated) =>
                Host.hostPort(allocated.forward.bind.host, allocated.reply.port).pipe(
                    Result.filterOrFail(({ port }) => port > 0, Function.constUndefined),
                    Result.mapError(SshError.from({ _tag: 'Protocol', detail: `remote port ${allocated.reply.port}` }, this.subject)),
                    Result.map((bind) => Forward.cases.Remote.make({ bind, connect: allocated.forward.connect })),
                    Effect.fromResult,
                ),
            ),
            Match.when({ forward: { _tag: 'Remote', bind: { _tag: 'HostPort', port: 0 } } }, (unallocated) => this.reject(unallocated.reply)),
            Match.when({ reply: { _tag: 'Ok' } }, () => Effect.succeed(forward)),
            Match.orElse((other) => this.reject(other.reply)),
        );
    });
    readonly proxy = Effect.fn('Mux.proxy')(() =>
        this.within(
            this.connect(wire.request.proxy, []).pipe(
                Effect.filterOrFail(
                    ({ reply }) => MuxReply.$is('Proxy')(reply),
                    ({ reply }) => this.reject(reply),
                ),
            ),
        ),
    );

    // --- [CHANNELS]

    readonly exec = Effect.fn('Mux.exec')(
        <E = never, R = never>(words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: SessionOptions<E, R> & { readonly format?: CommandLine.Format | undefined }) =>
            CommandLine.join(words, { format: options?.format ?? 'posix' }).pipe(
                Effect.fromResult,
                Effect.flatMap((line) => this.session({ name: 'exec', detail: 'exec', body: [line] }, options)),
            ),
        Mux.scoped,
    );
    readonly shell = Effect.fn('Mux.shell')(<E = never, R = never>(options?: SessionOptions<E, R>) => this.session({ name: 'shell', detail: 'shell', body: [] }, { ...options, stdin: options?.stdin ?? 'pipe' }).pipe(Mux.scoped));
    readonly subsystem = Effect.fn('Mux.subsystem')(
        { self: this },
        function* (this: Mux, name: string, maxFrame: number) {
            const channel = yield* this.channel('session', [], [{ name: 'subsystem', detail: `subsystem ${name}`, body: [name] }]);
            yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
            const frames = yield* Stream.toPull(Stream.unfold(new Uint8Array(), this.frames(yield* Stream.toPull(channel.stdout), { minimum: 1, maximum: maxFrame }, `${name} frame`)));
            return {
                nextFrame: Effect.mapBoth(frames, { onSuccess: Array.headNonEmpty, onFailure: (error) => (Cause.isDone(error) ? SshError.of({ _tag: 'Unreachable', output: `${name} stream closed` }, this.subject) : error) }),
                send: (type: number, ...fields: readonly Field[]) => channel.transmit(packFrame([type], fields)),
            };
        },
        Mux.scoped,
    );
    readonly dial = Effect.fn('Mux.dial')(
        { self: this },
        function* (this: Mux, target: Host.HostPort | NetAddress.UnixPathAddress) {
            const channel = yield* Match.valueTags(target, {
                HostPort: ({ host, port }) => this.channel('direct-tcpip', [Host.formatHost(host), port, '127.0.0.1', 65_535]),
                UnixPathAddress: ({ path }) => this.channel('direct-streamlocal@openssh.com', [path, '', 0]),
            });
            yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
            return Socket.make({
                reader: channel.stdout.pipe(
                    Stream.toPull,
                    Effect.flatMap(
                        Effect.fnUntraced(function* (pull) {
                            const abort = Deferred.makeUnsafe<never, Socket.SocketError>();
                            yield* Effect.addFinalizer(() => Deferred.fail(abort, Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code: 1006 }) })));
                            return {
                                pull: abort.pipe(Deferred.await, Effect.raceFirst(Effect.mapError(pull, (error) => Socket.SocketError.make({ reason: Cause.isDone(error) ? Socket.SocketCloseError.make({ code: 1000 }) : Socket.SocketReadError.make({ cause: error }) })))),
                                upgrade: Socket.SocketUpgradeError.unsupported,
                            };
                        }),
                    ),
                ),
                writer: Effect.acquireRelease(
                    Effect.succeed({
                        write: (chunk: Uint8Array | string | Socket.CloseEvent) =>
                            Match.value(chunk).pipe(
                                Match.when(Socket.isCloseEvent, (event) => Effect.mapError(event.code > 1000 ? Effect.ensuring(channel.eof, channel.close) : channel.eof, writeSocketError)),
                                Match.orElse((bytes) => Effect.mapError(channel.transmit(encodeChunk(bytes)), writeSocketError)),
                            ),
                        writeAll: (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.mapError(channel.transmitAll(chunks.map(encodeChunk)), writeSocketError),
                    }),
                    () => Effect.ignore(channel.eof),
                ),
            });
        },
        Mux.scoped,
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const packFrame = (prefix: readonly number[], fields: readonly Field[]): Uint8Array => {
    const writer = new SshWriter();
    writer.writeUint32(0);
    prefix.forEach((byte) => writer.writeUint8(byte));
    fields.forEach(
        Match.type<Field>().pipe(
            Match.when(Predicate.isNumber, (value) => writer.writeUint32(value)),
            Match.when(Predicate.isBigInt, (value) => writer.writeUint64(value)),
            Match.when(Predicate.isBoolean, (value) => writer.writeUint8(value ? 1 : 0)),
            Match.when(Predicate.isString, (value) => writer.writeString(value)),
            Match.when(Predicate.isUint8Array, (value) => writer.writeMpInt(value)),
            Match.when(Predicate.isObject, ({ raw }) => writer.writeBytes(raw)),
            Match.exhaustive,
        ),
    );
    const end = writer.getOffset();
    writer.seek(0);
    writer.writeUint32(end - 4);
    writer.seek(end);
    return writer.toUint8Array();
};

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

const dimensions = ({ cols = 80, rows = 24, widthPx = 0, heightPx = 0 }: NonNullable<SessionOptions<never, never>['pty']>) => [cols, rows, widthPx, heightPx];
const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk);
const writeSocketError = (cause: SshError) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });

const unreachableSystemTag = Match.type<unknown>().pipe(
    Match.withReturnType<PlatformError.SystemErrorTag>(),
    Match.when(Cause.isTimeoutError, () => 'TimedOut'),
    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason('SocketError', 'SocketOpenError')), ({ kind }) => (kind === 'Timeout' ? 'TimedOut' : 'Unknown')),
    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason('SocketError', 'SocketCloseError')), () => 'UnexpectedEof'),
    Match.orElse(() => 'Unknown'),
);

const encodeEndpoint = (endpoint: Host.HostPort | NetAddress.UnixPathAddress) =>
    Match.valueTags(endpoint, {
        HostPort: ({ host, port }) => [Host.formatHost(host), port] as const,
        UnixPathAddress: ({ path }) => [path, wire.streamlocal] as const,
    });
const encodeForward = (forward: Forward) => [wire.forward[forward._tag], ...encodeEndpoint(forward.bind), ...Forward.matchOrElse(forward, { Dynamic: () => ['socks', 0] as const }, ({ connect }) => encodeEndpoint(connect))];

const refusal = (reader: SshReader) => MuxReply.Refused({ detail: reader.readString() });
const muxReplies = new Map<number, (reader: SshReader) => MuxReply>([
    [wire.reply.ok, () => MuxReply.Ok()],
    [wire.reply.denied, refusal],
    [wire.reply.failure, refusal],
    [wire.reply.alive, (reader) => MuxReply.Alive({ pid: reader.readUint32() })],
    [wire.reply.remotePort, (reader) => MuxReply.RemotePort({ port: reader.readUint32() })],
    [wire.reply.proxy, () => MuxReply.Proxy()],
    [
        wire.reply.extInfo,
        (reader) => {
            const status = reader.readUint32();
            const message = reader.readString();
            return status === 1 ? MuxReply.ExtInfo({ message }) : MuxReply.Refused({ detail: message });
        },
    ],
]);

const channelMessages = new Map<number, (reader: SshReader) => ChannelMessage>([
    [wire.message.confirm, (reader) => ChannelMessage.OpenConfirmation({ remote: reader.readUint32(), window: reader.readUint32(), packet: reader.readUint32() })],
    [
        wire.message.fail,
        (reader) => {
            const detail = `${reader.readUint32()} ${reader.readString()}`.trim();
            reader.readString();
            return ChannelMessage.OpenFailure({ detail });
        },
    ],
    [wire.message.windowAdjust, (reader) => ChannelMessage.WindowAdjust({ bytes: reader.readUint32() })],
    [wire.message.data, (reader) => ChannelMessage.Data({ bytes: reader.readMpInt() })],
    [wire.message.extendedData, (reader) => ChannelMessage.ExtendedData({ dataType: reader.readUint32(), bytes: reader.readMpInt() })],
    [wire.message.eof, () => ChannelMessage.Eof()],
    [wire.message.close, () => ChannelMessage.Close()],
    [
        wire.message.request,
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
                Match.orElse(() => ChannelMessage.Request({ wantReply })),
            );
        },
    ],
    [wire.message.success, () => ChannelMessage.Reply({ ok: true })],
    [wire.message.failure, () => ChannelMessage.Reply({ ok: false })],
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mux };
