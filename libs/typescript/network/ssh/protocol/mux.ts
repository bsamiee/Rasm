import { makeNet } from '@effect/platform-node/NodeSocket';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader, SshWriter } from '@peculiar/ssh';
import { Signal } from '@rasm/process/posix/signal';
import { Array, Bytes, Cause, Data, Deferred, type Duration, Effect, Equal, Exit, Filter, flow, Function, Match, Number, Option, pipe, PlatformError, Predicate, Queue, Record, Redacted, Result, Scope, Semaphore, Sink, Stream, String, Struct, TxRef } from 'effect';
import { Host, type NetAddress } from 'effect/net';
import { type ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/errors';
import { Forward } from '#/forward';

// --- [VALUES] --------------------------------------------------------------------------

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
const terminatingSignals: ReadonlySet<ChildProcess.Signal> = new Set(['SIGHUP', 'SIGINT', 'SIGKILL', 'SIGQUIT', 'SIGTERM']);

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | boolean | string | Uint8Array | { readonly raw: Uint8Array };

type TerminalSize = { readonly cols?: number | undefined; readonly rows?: number | undefined; readonly widthPx?: number | undefined; readonly heightPx?: number | undefined };

type SessionOptions<E, R> = ChildProcess.KillOptions & { readonly env?: ChildProcess.CommandOptions['env']; readonly pty?: (TerminalSize & { readonly term?: string | undefined; readonly modes?: Uint8Array | undefined }) | undefined; readonly stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R> | undefined };

type MuxReply = Data.TaggedEnum<{ readonly Ok: object; readonly Refused: { readonly detail: string }; readonly Alive: { readonly pid: number }; readonly RemotePort: { readonly port: number }; readonly ExtInfo: { readonly message: string }; readonly Proxy: object; readonly Closed: object }>;

const MuxReply = Data.taggedEnum<MuxReply>();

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

const ChannelMessage = Data.taggedEnum<ChannelMessage>();

class Mux extends Data.Class<{ readonly control: string; readonly subject: string; readonly timeout: Duration.Input }> {
    static readonly scoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>): Effect.fn.Return<A, E, R | Scope.Scope> {
        const scope = Scope.forkUnsafe(yield* Effect.scope);
        return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
    });

    static readonly toPlatformError = (error: SshError, { onSftp, ...target }: Pick<Parameters<typeof PlatformError.systemError>[0], 'module' | 'method' | 'pathOrDescriptor'> & { readonly onSftp?: (code: number) => PlatformError.PlatformError }): PlatformError.PlatformError => {
        const system = (_tag: PlatformError.SystemErrorTag) => PlatformError.systemError({ ...target, _tag, description: error.message, cause: error });
        return SshError.fields.reason.match(error.reason, {
            Unreachable: () => system(unreachableSystemTag(error.cause)),
            Disconnected: () => system(Cause.isTimeoutError(error.cause) ? 'TimedOut' : 'UnexpectedEof'),
            Refused: () => system('PermissionDenied'),
            Protocol: () => system('InvalidData'),
            Sftp: ({ code }) => onSftp?.(code) ?? system('Unknown'),
        });
    };

    // --- [WIRE]

    private readonly within = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.timeout(effect, this.timeout).pipe(Effect.catchTag('TimeoutError', SshError.from({ _tag: 'Unreachable' }, this.subject)));

    private readonly reject = (reply: MuxReply) =>
        Match.value(reply).pipe(
            Match.tags({ Refused: ({ detail }) => SshError.of({ _tag: 'Refused', detail }, this.subject), Closed: () => SshError.of({ _tag: 'Unreachable' }, this.subject) }),
            Match.orElse(({ _tag }) => SshError.of({ _tag: 'Protocol', detail: `reply ${_tag}` }, this.subject)),
        );

    private readonly frames = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, { minimum = 0, maximum = 256 * 1024, label = 'frame' } = {}) =>
        Effect.fnUntraced({ self: this }, function* (this: Mux, buffer: Uint8Array) {
            const header = yield* gather(pull, 4, buffer);
            const length = yield* Effect.fromResult(Result.liftPredicate(new SshReader(header).readUint32(), Number.between({ minimum, maximum }), (refused) => SshError.of({ _tag: 'Protocol', detail: `${label} length ${refused}` }, this.subject, refused)));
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
            yield* Effect.try({ try: () => [greeting.readUint32(), greeting.readUint32()] as const, catch: () => protocol(`hello length ${hello.length}`) }).pipe(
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
                        const [code, id] = yield* Result.try({ try: () => [reader.readUint32(), reader.readUint32()] as const, catch: () => `reply length ${frame.length}` });
                        const label = `reply 0x${code.toString(16).padStart(8, '0')}`;
                        const parse = yield* Result.fromNullishOr(muxReplies.get(code), () => label);
                        yield* Result.liftPredicate(id, Equal.equals(wire.id), (found) => `${label} id ${found}`);
                        const parsed = yield* Result.try({ try: () => parse(reader), catch: Function.constUndefined }).pipe(
                            Result.filterOrFail(() => reader.remaining() === 0, Function.constUndefined),
                            Result.mapError(() => `${label} length ${frame.length}`),
                            Result.filterOrFail(
                                Predicate.or(MuxReply.$is('Proxy'), () => tail.length === 0),
                                () => `${label} trailing ${tail.length}`,
                            ),
                        );
                        return [parsed, tail] as const;
                    }).pipe(Result.mapError(protocol), Effect.fromResult),
                ),
                Effect.catchReason('SocketError', 'SocketCloseError', () => Effect.succeed([MuxReply.Closed(), new Uint8Array()] as const)),
            );
            return { reply, rest, pull, writer };
        },
        (effect) => Effect.catchTag(effect, 'SocketError', SshError.from({ _tag: 'Unreachable' }, this.subject)),
    );

    private readonly request = <R extends MuxReply>(guard: Predicate.Refinement<MuxReply, R>, type: number, body: readonly Field[] = []) => this.connect(type, body).pipe(this.within, Effect.map(Struct.get('reply')), Effect.scoped, Effect.filterOrFail(guard, this.reject));

    private readonly channel = Effect.fnUntraced({ self: this }, function* (this: Mux, kind: string, fields: readonly Field[], requests: readonly { readonly name: string; readonly detail?: string; readonly body: readonly Field[]; readonly commits?: boolean }[] = [], commitOnOpen: boolean = false) {
        const unreachable = SshError.from({ _tag: 'Unreachable' }, this.subject);
        const protocol = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, this.subject);
        const lost = (dispatched: boolean, detail: string) => SshError.from(dispatched ? { _tag: 'Disconnected', detail } : { _tag: 'Unreachable' }, this.subject);
        const { rest, pull, writer } = yield* this.proxy();
        const readMessage = flow(
            this.frames(pull),
            Effect.flatMap(([frame, tail]) =>
                Result.gen(function* () {
                    const reader = new SshReader(frame);
                    const [pad, type, recipient] = yield* Result.try({ try: () => [reader.readUint8(), reader.readUint8(), reader.readUint32()] as const, catch: () => `truncated length ${frame.length}` });
                    yield* Result.liftPredicate(pad, Equal.equals(0), (found) => `pad ${found}`);
                    const parse = yield* Result.fromNullishOr(channelMessages.get(type), () => `unknown message ${type}`);
                    yield* Result.liftPredicate(recipient, Equal.equals(0), (found) => `recipient ${found}`);
                    const message = yield* Result.try({ try: () => parse(reader), catch: () => `malformed message ${type}` }).pipe(
                        Result.filterOrFail((parsed) => parsed._tag !== 'OpenConfirmation' || parsed.packet !== 0, Function.constant('zero max packet size')),
                        Result.filterOrFail(
                            Predicate.or(ChannelMessage.$is('Request'), () => reader.remaining() === 0),
                            () => `trailing ${reader.remaining()}`,
                        ),
                    );
                    return [message, tail] as const;
                }).pipe(Result.mapError(SshError.from({ _tag: 'Protocol', detail: `message ${frame.subarray(0, 2).join(' ')} length ${frame.length}` }, this.subject)), Effect.fromResult),
            ),
        );
        const { remote, window, packet, buffered } = yield* writer.write(packFrame([0, wire.message.open], [kind, 0, wire.window, wire.packet, ...fields])).pipe(
            Effect.andThen(readMessage(rest)),
            Effect.catchTag('SocketError', unreachable),
            this.within,
            Effect.flatMap(([opening, tail]) =>
                Match.value(opening).pipe(
                    Match.tags({ OpenConfirmation: (confirmed) => Result.succeed({ ...confirmed, buffered: tail }), OpenFailure: ({ detail }) => Result.fail(SshError.of({ _tag: 'Refused', detail }, this.subject)) }),
                    Match.orElse(() => Result.fail(protocol('message before open'))),
                    Effect.fromResult,
                ),
            ),
        );
        const status = Deferred.makeUnsafe<ChildProcessSpawner.ExitStatus, SshError>();
        const initialWindow: Result.Result<number, SshError> = Result.succeed(window);
        const state = TxRef.makeUnsafe({ windowBytes: initialWindow, windowDelta: 0, dispatched: commitOnOpen, closeSent: false, remoteClosed: false, pendingReply: Option.none<Deferred.Deferred<boolean, SshError>>() });
        const writeLock = Semaphore.makeUnsafe(1);
        const frameLock = Semaphore.makeUnsafe(1);
        const [data, extended] = yield* Effect.all([Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>()]);
        const writeFrame = (dispatched: boolean, type: number, ...body: readonly Field[]) => Effect.mapError(writer.write(packFrame([0, type], [remote, ...body])), lost(dispatched, 'connection lost'));
        const sendChannel = (type: number, ...body: readonly Field[]) =>
            TxRef.get(state).pipe(
                Effect.flatMap(({ closeSent, dispatched }) => (closeSent ? SshError.of(dispatched ? { _tag: 'Disconnected', detail: 'channel closed' } : { _tag: 'Protocol', detail: 'channel closed' }, this.subject) : writeFrame(dispatched, type, ...body))),
                frameLock.withPermit,
            );
        const sendClose = writer.write(packFrame([0, wire.message.close], [remote])).pipe(Effect.ignore, Effect.when(TxRef.modify(state, (current) => [!current.closeSent, { ...current, closeSent: true }])), Effect.uninterruptible, frameLock.withPermit);
        const sendEof = TxRef.modify(state, (current) => [!current.closeSent && Result.isSuccess(current.windowBytes) ? Option.some(current.dispatched) : Option.none(), { ...current, windowBytes: Result.flatMap(current.windowBytes, () => Result.fail(protocol('write after eof'))) }]).pipe(
            Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: (dispatched) => writeFrame(dispatched, wire.message.eof) })),
            Effect.uninterruptible,
            frameLock.withPermit,
        );
        const failChannel = (error: SshError) =>
            TxRef.modify(state, (current) => [current.pendingReply, { ...current, windowBytes: Result.andThen(current.windowBytes, Result.fail(error)) }]).pipe(
                Effect.flatMap((reply) => Effect.all([Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), reply.pipe(Option.map(Deferred.fail(error)), Effect.transposeOption)], { discard: true })),
            );
        const asLost = (detail: string) => (cause?: unknown) => TxRef.get(state).pipe(Effect.map(({ dispatched }) => lost(dispatched, detail)(cause)));
        const failLost = (detail: string) => (cause?: unknown) => asLost(detail)(cause).pipe(Effect.flatMap(failChannel));
        const closeOutputs = Effect.all([TxRef.update(state, (current) => ({ ...current, remoteClosed: true })), Queue.end(data), Queue.end(extended)], { discard: true });
        const creditBytes = (length: number) =>
            TxRef.modify(state, (current) => {
                const received = current.windowDelta + length;
                const due = !current.remoteClosed && received >= wire.window / 2 ? received : 0;
                return [due, { ...current, windowDelta: received - due }];
            }).pipe(
                Effect.flatMap((due) => (due > 0 ? sendChannel(wire.message.windowAdjust, due).pipe(Effect.ignore) : Effect.void)),
                Effect.uninterruptible,
            );
        yield* Stream.unfold(buffered, readMessage).pipe(
            Stream.runForEachWhile((message) =>
                ChannelMessage.$match(message, {
                    OpenConfirmation: () => protocol('duplicate open confirmation'),
                    OpenFailure: ({ detail }) => protocol(`unexpected open failure: ${detail}`),
                    WindowAdjust: ({ bytes }) =>
                        TxRef.modify(state, (current) => {
                            const windowBytes = Result.map(current.windowBytes, Number.sum(bytes));
                            return [windowBytes, { ...current, windowBytes }];
                        }).pipe(Effect.filterOrFail(Result.match({ onFailure: Function.constTrue, onSuccess: Number.isLessThanOrEqualTo(0xff_ff_ff_ff) }), () => protocol('window overflow'))),
                    Data: ({ bytes }) => Queue.offer(data, bytes),
                    ExtendedData: ({ dataType, bytes }) => (dataType === wire.stderr ? Queue.offer(extended, bytes) : creditBytes(bytes.length)),
                    Eof: () => closeOutputs,
                    Close: () => Effect.all([closeOutputs, sendClose, failLost('channel closed without exit status')()], { discard: true }),
                    Exit: ({ status: exitStatus }) => Deferred.succeed(status, exitStatus),
                    Request: ({ wantReply }) => (wantReply ? sendChannel(wire.message.failure).pipe(Effect.ignore) : Effect.void),
                    Reply: ({ ok }) => TxRef.modify(state, (current) => [current.pendingReply, { ...current, pendingReply: Option.none() }]).pipe(Effect.flatMap(Option.match({ onNone: () => protocol('unexpected reply'), onSome: Deferred.succeed(ok) }))),
                }).pipe(Effect.as(message._tag !== 'Close')),
            ),
            Effect.catchTags({ SocketError: failLost('connection lost'), SshError: failChannel }),
            Effect.tapDefect(failLost('channel defect')),
            Effect.tapCause(Effect.logError),
            Effect.forkScoped,
        );
        yield* Effect.addFinalizer(() => sendClose);
        const transmitChunk = (bytes: Uint8Array) =>
            Effect.uninterruptibleMask((restore) => {
                const transmitFrom = (offset: number): Effect.Effect<void, SshError> =>
                    (offset < bytes.length
                        ? Effect.gen(function* () {
                              const current = yield* TxRef.get(state);
                              const available = yield* Effect.fromResult(current.windowBytes);
                              const size = Math.min(available, bytes.length - offset, packet);
                              yield* size === 0 ? Effect.txRetry : TxRef.set(state, { ...current, windowBytes: Result.succeed(available - size) });
                              return size;
                          }).pipe(
                              Effect.tx,
                              restore,
                              offset > 0 ? Effect.onInterrupt(() => Effect.andThen(sendClose, failChannel(protocol('interrupted mid-frame')))) : Function.identity,
                              Effect.tap((size) => sendChannel(wire.message.data, bytes.subarray(offset, offset + size))),
                              Effect.flatMap((size) => transmitFrom(offset + size)),
                          )
                        : Effect.void
                    ).pipe(Effect.asVoid);
                return transmitFrom(0);
            });
        yield* Effect.forEach(
            requests,
            ({ name, detail = name, body, commits = false }) => {
                const reply = Deferred.makeUnsafe<boolean, SshError>();
                return TxRef.modify(state, (current) => {
                    const ready = current.closeSent ? Result.andThen(current.windowBytes, Result.fail(protocol('channel closed'))) : current.windowBytes;
                    return [ready, Result.isSuccess(ready) ? { ...current, dispatched: current.dispatched || commits, pendingReply: Option.some(reply) } : current] as const;
                }).pipe(
                    Effect.flatMap(Effect.fromResult),
                    Effect.andThen(sendChannel(wire.message.request, name, true, ...body)),
                    Effect.uninterruptible,
                    Effect.andThen(Deferred.await(reply)),
                    Effect.filterOrFail(Function.identity, () => SshError.of({ _tag: 'Refused', detail }, this.subject)),
                );
            },
            { discard: true },
        ).pipe(
            Effect.timeout(this.timeout),
            Effect.catchTag('TimeoutError', (cause) => asLost('timed out awaiting channel reply')(cause).pipe(Effect.flatMap(Effect.fail))),
        );
        return {
            transmit: (bytes: Uint8Array) => writeLock.withPermit(transmitChunk(bytes)),
            transmitAll: (chunks: readonly Uint8Array[]) => writeLock.withPermit(Effect.forEach(chunks, transmitChunk, { discard: true })),
            status,
            eof: writeLock.withPermit(sendEof),
            closeInput: sendEof,
            close: sendClose,
            request: (name: string, ...body: readonly Field[]) => sendChannel(wire.message.request, name, false, ...body),
            stdout: Stream.tap(Stream.fromQueue(data), ({ length }) => creditBytes(length)),
            stderr: Stream.tap(Stream.fromQueue(extended), ({ length }) => creditBytes(length)),
        };
    });

    private readonly session = <E, R>(request: { readonly name: string; readonly body: readonly Field[] }, options?: SessionOptions<E, R>) =>
        Effect.gen({ self: this }, function* () {
            const channel = yield* this.channel(
                'session',
                [],
                [
                    ...Record.collect(Record.filter(options?.env ?? {}, Predicate.isNotUndefined), (key, value) => ({ name: 'env', detail: `env ${key}`, body: [key, Predicate.isString(value) ? value : Redacted.value(value)] })),
                    ...Array.fromNullishOr(options?.pty).map((pty) => ({ name: 'pty-req', body: [pty.term ?? 'xterm-256color', ...dimensions(pty), pty.modes ?? Uint8Array.of(0)] })),
                    { ...request, commits: true },
                ],
            );
            const signal = (name: ChildProcess.Signal) => channel.request('signal', Signal.shortName(name));
            const kill = (killOptions?: ChildProcess.KillOptions) => {
                const name = killOptions?.killSignal ?? 'SIGTERM';
                return (terminatingSignals.has(name) ? Effect.ignore(channel.closeInput) : Effect.void).pipe(
                    Effect.andThen(signal(name)),
                    Effect.andThen(
                        Option.fromUndefinedOr(killOptions?.forceKillAfter).pipe(
                            Option.filter(() => name !== 'SIGKILL'),
                            Option.map((duration) => Deferred.await(channel.status).pipe(Effect.exit, Effect.timeoutOrElse({ duration, orElse: () => Effect.ignore(signal('SIGKILL')) }))),
                            Effect.transposeOption,
                        ),
                    ),
                    Effect.when(Effect.sync(() => !Deferred.isDoneUnsafe(channel.status))),
                    Effect.asVoid,
                );
            };
            yield* Effect.addFinalizer(() => Effect.ignore(kill({ killSignal: options?.killSignal, forceKillAfter: options?.forceKillAfter })));
            const stdinFailure = Deferred.makeUnsafe<never, E>();
            yield* Match.value(options?.stdin).pipe(
                Match.when(Predicate.isUndefined, () => Effect.ignore(channel.eof)),
                Match.when(Predicate.isString, () => Effect.void),
                Match.orElse((input) =>
                    input.pipe(
                        Stream.mapError((error) => ({ error })),
                        Stream.runForEachArray(channel.transmitAll),
                        Effect.catchTag('SshError', Function.constant(Effect.void)),
                        Effect.mapError(Struct.get('error')),
                        Effect.ensuring(Effect.ignore(channel.eof)),
                        Effect.onErrorIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Deferred.failCause(stdinFailure, cause)),
                        Effect.ignore,
                        Effect.forkScoped,
                    ),
                ),
            );
            return {
                ...Struct.pick(channel, ['stdout', 'stderr', 'eof']),
                stdin: Sink.forEachArray(channel.transmitAll).pipe(Sink.mapEffect(() => channel.eof)),
                write: channel.transmit,
                resize: (size: TerminalSize) => channel.request('window-change', ...dimensions(size)),
                signal,
                kill,
                exit: stdinFailure.pipe(Deferred.await, Effect.raceFirst(Deferred.await(channel.status)), Effect.tap(stdinFailure.pipe(Deferred.poll, Effect.flatMap(Effect.transposeOption)))),
            };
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
    readonly forward = Effect.fn('Mux.forward')((forward: Forward) =>
        Match.value(forward).pipe(
            Match.when({ _tag: 'Remote', bind: { _tag: 'HostPort', port: 0 } }, ({ bind, connect }) =>
                this.request(MuxReply.$is('RemotePort'), wire.request.open, encodeForward(forward)).pipe(
                    Effect.flatMap(({ port }) =>
                        Host.hostPort(bind.host, port).pipe(
                            Result.filterOrFail((allocated) => allocated.port > 0, Function.constUndefined),
                            Result.mapError(SshError.from({ _tag: 'Protocol', detail: `remote port ${port}` }, this.subject)),
                            Result.map((allocated) => Forward.cases.Remote.make({ bind: allocated, connect })),
                            Effect.fromResult,
                        ),
                    ),
                ),
            ),
            Match.orElse((fixed) => Effect.as(this.request(MuxReply.$is('Ok'), wire.request.open, encodeForward(fixed)), fixed)),
        ),
    );
    readonly proxy = Effect.fn('Mux.proxy')(() =>
        this.connect(wire.request.proxy, []).pipe(
            Effect.filterOrFail(Predicate.Struct({ reply: MuxReply.$is('Proxy') }), ({ reply }) => this.reject(reply)),
            this.within,
        ),
    );

    // --- [CHANNELS]

    readonly exec = Effect.fn('Mux.exec')(
        <E = never, R = never>(words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: SessionOptions<E, R> & { readonly format?: CommandLine.Format | undefined }) =>
            CommandLine.join(words, options).pipe(
                Effect.fromResult,
                Effect.flatMap((line) => this.session({ name: 'exec', body: [line] }, options)),
            ),
        Mux.scoped,
    );
    readonly shell = Effect.fn('Mux.shell')(<E = never, R = never>(options?: SessionOptions<E, R>) => this.session({ name: 'shell', body: [] }, { ...options, stdin: options?.stdin ?? 'pipe' }).pipe(Mux.scoped));
    readonly subsystem = Effect.fn('Mux.subsystem')(
        { self: this },
        function* (this: Mux, name: string, maxFrame: number) {
            const channel = yield* this.channel('session', [], [{ name: 'subsystem', detail: `subsystem ${name}`, body: [name], commits: true }]);
            yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
            const frames = yield* Stream.toPull(Stream.unfold(new Uint8Array(), this.frames(yield* Stream.toPull(channel.stdout), { minimum: 1, maximum: maxFrame, label: `${name} frame` })));
            return {
                nextFrame: Effect.mapBoth(frames, { onSuccess: Array.headNonEmpty, onFailure: (error) => (Cause.isDone(error) ? SshError.of({ _tag: 'Disconnected', detail: `${name} stream closed` }, this.subject) : error) }),
                send: (type: number, ...fields: readonly Field[]) => channel.transmit(packFrame([type], fields)),
            };
        },
        Mux.scoped,
    );
    readonly dial = Effect.fn('Mux.dial')(
        { self: this },
        function* (this: Mux, target: Host.HostPort | NetAddress.UnixPathAddress) {
            const channel = yield* Match.valueTags(target, { HostPort: ({ host, port }) => this.channel('direct-tcpip', [Host.formatHost(host), port, '127.0.0.1', 65_535], [], true), UnixPathAddress: ({ path }) => this.channel('direct-streamlocal@openssh.com', [path, '', 0], [], true) });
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
                                Match.when(Socket.isCloseEvent, ({ code }) => (code > 1000 ? Effect.ensuring(channel.eof, channel.close) : channel.eof)),
                                Match.orElse((bytes) => channel.transmit(encodeChunk(bytes))),
                                Effect.mapError(writeSocketError),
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
            ? Effect.succeed(chunks.length > 1 ? Bytes.concat(chunks) : (chunks[0] ?? initial))
            : Effect.flatMap(pull, (incoming) =>
                  collect(
                      [...chunks, ...incoming],
                      incoming.reduce((sum, chunk) => sum + chunk.length, total),
                  ),
              );
    return collect(initial.length === 0 ? [] : [initial], initial.length);
};

const dimensions = ({ cols = 80, rows = 24, widthPx = 0, heightPx = 0 }: TerminalSize) => [cols, rows, widthPx, heightPx];
const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk);
const writeSocketError = (cause: SshError) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });

const unreachableSystemTag = Match.type<unknown>().pipe(
    Match.withReturnType<PlatformError.SystemErrorTag>(),
    Match.when(Cause.isTimeoutError, () => 'TimedOut'),
    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason<Socket.SocketError>()('SocketError', 'SocketOpenError')), ({ kind }) => (kind === 'Timeout' ? 'TimedOut' : 'Unknown')),
    Match.whenFilter(Filter.compose(Filter.fromPredicate(Socket.isSocketError), Filter.reason<Socket.SocketError>()('SocketError', 'SocketCloseError')), () => 'UnexpectedEof'),
    Match.orElse(() => 'Unknown'),
);

const encodeEndpoint = (endpoint: Host.HostPort | NetAddress.UnixPathAddress) => Match.valueTags(endpoint, { HostPort: ({ host, port }) => [Host.formatHost(host), port] as const, UnixPathAddress: ({ path }) => [path, wire.streamlocal] as const });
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
            const code = reader.readUint32();
            const description = reader.readString();
            reader.readString();
            return ChannelMessage.OpenFailure({ detail: `${code} ${description}`.trim() });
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
