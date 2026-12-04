import { makeNet } from '@effect/platform-node/NodeSocket';
import { Array, Boolean, Bytes, Cause, Data, Deferred, Duration, Effect, Exit, Fiber, Function, Match, Number, Option, Predicate, Queue, Record, Redacted, Ref, Result, Scope, Stream, TxRef } from 'effect';
import { Host as Address, type NetAddress } from 'effect/net';
import { type ChildProcess, CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { SshError } from '#/error';
import { Forward } from '#/forward';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | boolean | string | Uint8Array;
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
    ExtendedData: { readonly bytes: Uint8Array };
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
    maxFrame: 256 * 1024,
    streamlocal: 0xff_ff_ff_fe,
    forward: { Local: 1, Remote: 2, Dynamic: 3 },
    request: { hello: 0x00_00_00_01, alive: 0x10_00_00_04, terminate: 0x10_00_00_05, open: 0x10_00_00_06, close: 0x10_00_00_07, stop: 0x10_00_00_09, proxy: 0x10_00_00_0f, info: 0x20_00_00_01 },
    reply: { ok: 0x80_00_00_01, denied: 0x80_00_00_02, failure: 0x80_00_00_03, alive: 0x80_00_00_05, remotePort: 0x80_00_00_07, proxy: 0x80_00_00_0f, extInfo: 0x90_00_00_01 },
} as const;
const ssh = {
    window: 64 * 32 * 1024,
    packet: 32 * 1024,
    origin: ['127.0.0.1', 65_535],
    message: { open: 90, confirm: 91, fail: 92, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, close: 97, request: 98, success: 99, failure: 100 },
} as const;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

// --- [MODELS] --------------------------------------------------------------------------

const MuxReply = Data.taggedEnum<MuxReply>();
const ChannelMessage = Data.taggedEnum<ChannelMessage>();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WIRE]

const encodeU32 = (value: number) => Uint8Array.of(value >>> 24, value >>> 16, value >>> 8, value);
const pack = (head: readonly Uint8Array[], fields: readonly Field[]) => {
    const body = [
        ...head,
        ...fields.flatMap((field) =>
            Match.value(Predicate.isString(field) ? encoder.encode(field) : field).pipe(
                Match.when(Predicate.isNumber, (value) => [encodeU32(value)]),
                Match.when(Predicate.isBoolean, (value) => [Uint8Array.of(value ? 1 : 0)]),
                Match.orElse((bytes) => [encodeU32(bytes.length), bytes]),
            ),
        ),
    ];
    return Array.prepend(body, encodeU32(body.reduce((total, { length }) => total + length, 0)));
};
const readU32 = (frame: Uint8Array, offset: number): Result.Result<number, void> => (offset + 4 <= frame.length ? Result.succeed(new DataView(frame.buffer, frame.byteOffset + offset, 4).getUint32(0)) : Result.failVoid);
const readString = (frame: Uint8Array, offset: number) => Result.flatMap(readU32(frame, offset), (length) => (offset + 4 + length <= frame.length ? Result.succeed(frame.subarray(offset + 4, offset + 4 + length)) : Result.failVoid));
const gather = (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, need: number, chunks: readonly Uint8Array[], total: number): Effect.Effect<Uint8Array, Socket.SocketError> => {
    if (total >= need) {
        return Effect.succeed(chunks.length === 1 && chunks[0] !== undefined ? chunks[0] : Bytes.concat(chunks));
    }
    return Effect.flatMap(pull, (incoming) => gather(pull, need, [...chunks, ...incoming], total + incoming.reduce((sum, { length }) => sum + length, 0)));
};
const readFrame = (pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, Socket.SocketError>, subject: string) =>
    Effect.fnUntraced(function* (buffer: Uint8Array) {
        const header = yield* gather(pull, 4, buffer.length === 0 ? [] : [buffer], buffer.length);
        const length = new DataView(header.buffer, header.byteOffset, 4).getUint32(0);
        yield* length > mux.maxFrame ? SshError.of({ _tag: 'Protocol', detail: `frame length ${length}` }, subject)() : Effect.void;
        const packet = yield* gather(pull, 4 + length, [header], header.length);
        return [packet.subarray(4, 4 + length), packet.subarray(4 + length)] as const;
    });

// --- [CONTROL]

const encodeEndpoint = (endpoint: Address.HostPort | NetAddress.UnixPathAddress) =>
    Match.valueTags(endpoint, {
        HostPort: ({ host, port }) => [Address.formatHost(host), port] as const,
        UnixPathAddress: ({ path }) => [path, mux.streamlocal] as const,
    });
const encodeForward = (forward: Forward) => [mux.forward[forward._tag], ...encodeEndpoint(forward.bind), ...Forward.matchOrElse(forward, { Dynamic: () => ['socks', 0] as const }, ({ connect }) => encodeEndpoint(connect))] as const;
const parseRefusal = (frame: Uint8Array) => Result.map(readString(frame, 8), (bytes) => MuxReply.Refused({ detail: decoder.decode(bytes) }));
const muxReplies = new Map<number, (frame: Uint8Array) => Result.Result<MuxReply, void>>([
    [mux.reply.ok, () => Result.succeed(MuxReply.Ok())],
    [mux.reply.denied, parseRefusal],
    [mux.reply.failure, parseRefusal],
    [mux.reply.alive, (frame) => Result.map(readU32(frame, 8), (pid) => MuxReply.Alive({ pid }))],
    [mux.reply.remotePort, (frame) => Result.map(readU32(frame, 8), (port) => MuxReply.RemotePort({ port }))],
    [mux.reply.proxy, () => Result.succeed(MuxReply.Proxy())],
    [mux.reply.extInfo, (frame) => Result.map(readString(frame, 12), (bytes) => MuxReply.ExtInfo({ message: decoder.decode(bytes) }))],
]);
const verifyHello = (frame: Uint8Array) =>
    Result.gen(function* () {
        const [type, version] = yield* Result.all([readU32(frame, 0), readU32(frame, 4)]).pipe(Result.mapError(Function.constant(`hello length ${frame.length}`)));
        return yield* type === mux.request.hello && version === mux.version ? Result.void : Result.fail(`hello 0x${type.toString(16).padStart(8, '0')} version ${version}`);
    });
const decodeReply = ([frame, rest]: readonly [Uint8Array, Uint8Array]) =>
    Result.gen(function* () {
        const [type, id] = yield* Result.all([readU32(frame, 0), readU32(frame, 4)]).pipe(Result.mapError(Function.constant(`reply length ${frame.length}`)));
        const code = `reply 0x${type.toString(16).padStart(8, '0')}`;
        const parser = yield* Option.fromUndefinedOr(muxReplies.get(type)).pipe(Result.fromOption(Function.constant(code)));
        yield* id === mux.id ? Result.void : Result.fail(`${code} id ${id}`);
        yield* rest.length === 0 ? Result.void : Result.fail(`${code} trailing ${rest.length}`);
        return yield* parser(frame).pipe(Result.mapError(Function.constant(`${code} length ${frame.length}`)));
    });
const acquireScoped = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Scope.Scope>) {
    const scope = yield* Scope.fork(yield* Effect.scope);
    return yield* Scope.provide(effect, scope).pipe(Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))));
});
const connect = Effect.fnUntraced(
    function* (control: string, subject: string, _timeout: Duration.Input, type: number, ...body: readonly (number | string)[]) {
        const protocol = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, subject)();
        yield* Effect.annotateCurrentSpan('server.address', subject);
        const raw = yield* makeNet({ path: control });
        const socket = Socket.make({ reader: Effect.succeed(yield* raw.reader), writer: raw.writer });
        const [pull, writer] = yield* Effect.all([Socket.readerBytes(socket), socket.writer]);
        const nextFrame = readFrame(pull, subject);
        yield* writer.writeAll(pack([], [mux.request.hello, mux.version]));
        const [hello, buffer] = yield* nextFrame(new Uint8Array());
        yield* verifyHello(hello).pipe(Result.mapError(protocol), Effect.fromResult);
        yield* writer.writeAll(pack([], [type, mux.id, ...body]));
        const reply = yield* nextFrame(buffer).pipe(
            Effect.flatMap((packet) => decodeReply(packet).pipe(Result.mapError(protocol), Effect.fromResult)),
            Effect.catchReason('SocketError', 'SocketCloseError', () => Effect.succeed(MuxReply.Closed())),
        );
        return { reply, socket, pull, writer };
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

const parseChannelRequest = (frame: Uint8Array) =>
    Result.gen(function* () {
        const name = yield* readString(frame, 6);
        const offset = 10 + name.length;
        const wantReply = yield* Option.fromUndefinedOr(frame[offset]).pipe(Result.fromOption(Function.constVoid));
        return yield* Match.value(decoder.decode(name)).pipe(
            Match.when('exit-status', () => Result.map(readU32(frame, offset + 1), (code) => ChannelMessage.ExitStatus({ code }))),
            Match.when('exit-signal', () => Result.map(readString(frame, offset + 1), (signal) => ChannelMessage.ExitSignal({ signal: decoder.decode(signal) }))),
            Match.orElse(() => Result.succeed(ChannelMessage.Request({ reply: wantReply !== 0 }))),
        );
    });
const channelMessages = new Map<number, (frame: Uint8Array) => Result.Result<ChannelMessage, void>>([
    [ssh.message.confirm, (frame) => Result.flatMap(Result.all([readU32(frame, 6), readU32(frame, 10), readU32(frame, 14)]), ([remote, window, packet]) => (packet > 0 ? Result.succeed(ChannelMessage.OpenConfirmation({ remote, window, packet })) : Result.failVoid))],
    [ssh.message.fail, (frame) => Result.map(Result.all([readU32(frame, 6), readString(frame, 10)]), ([code, description]) => ChannelMessage.OpenFailure({ detail: `${code} ${decoder.decode(description)}`.trim() }))],
    [ssh.message.windowAdjust, (frame) => Result.map(readU32(frame, 6), (bytes) => ChannelMessage.WindowAdjust({ bytes }))],
    [ssh.message.data, (frame) => Result.map(readString(frame, 6), (bytes) => ChannelMessage.Data({ bytes }))],
    [ssh.message.extendedData, (frame) => Result.map(readString(frame, 10), (bytes) => ChannelMessage.ExtendedData({ bytes }))],
    [ssh.message.eof, () => Result.succeed(ChannelMessage.Eof())],
    [ssh.message.close, () => Result.succeed(ChannelMessage.Close())],
    [ssh.message.request, parseChannelRequest],
    [ssh.message.success, () => Result.succeed(ChannelMessage.Reply({ ok: true }))],
    [ssh.message.failure, () => Result.succeed(ChannelMessage.Reply({ ok: false }))],
]);
const decodeChannel = (frame: Uint8Array, subject: string) => {
    const [, type] = frame;
    const parser = type === undefined ? undefined : channelMessages.get(type);
    return Effect.fromResult(Result.mapError(parser === undefined ? Result.failVoid : parser(frame), SshError.of({ _tag: 'Protocol', detail: `message ${frame.subarray(0, 2).join(' ')} length ${frame.length}` }, subject)));
};
const withTimeout = <A, E, R>(effect: Effect.Effect<A, E, R>, subject: string, timeout: Duration.Input) => effect.pipe(Effect.timeout(timeout), Effect.catchTag('TimeoutError', SshError.of({ _tag: 'Unreachable' }, subject)));
const openChannel = Effect.fnUntraced(function* (control: string, subject: string, kind: string, fields: readonly Field[]) {
    const unreachable = SshError.of({ _tag: 'Unreachable' }, subject);
    const { reply, pull, writer } = yield* connect(control, subject, Duration.infinity, mux.request.proxy);
    yield* reply._tag === 'Proxy' ? Effect.void : reject(subject, reply);
    const [confirmOpen, replies, data, extended, status, windowBytes, windowDelta] = yield* Effect.all([
        Deferred.make<{ readonly remote: number; readonly packet: number }, SshError>(),
        Queue.unbounded<boolean, SshError>(),
        Queue.unbounded<Uint8Array, SshError | Cause.Done>(),
        Queue.unbounded<Uint8Array, SshError | Cause.Done>(),
        Deferred.make<number, SshError>(),
        TxRef.make<Result.Result<number, SshError>>(Result.succeed(0)),
        Ref.make(0),
    ]);
    const send = (type: number, ...body: readonly Field[]) => Effect.mapError(writer.writeAll(pack([Uint8Array.of(0, type)], body)), unreachable);
    const failChannel = (error: SshError) => Effect.all([Deferred.fail(confirmOpen, error), Queue.fail(replies, error), Queue.fail(data, error), Queue.fail(extended, error), Deferred.fail(status, error), TxRef.set(windowBytes, Result.fail(error))], { discard: true });
    const closeOutputs = Effect.all([Queue.end(data), Queue.end(extended)], { discard: true });
    const dispatch = ChannelMessage.$match({
        OpenConfirmation: ({ remote, window, packet }) => Effect.andThen(TxRef.set(windowBytes, Result.succeed(window)), Deferred.succeed(confirmOpen, { remote, packet })),
        OpenFailure: ({ detail }) => Deferred.fail(confirmOpen, SshError.of({ _tag: 'Refused', detail }, subject)()),
        WindowAdjust: ({ bytes }) => TxRef.update(windowBytes, Result.map(Number.sum(bytes))),
        Data: ({ bytes }) => Queue.offer(data, bytes),
        ExtendedData: ({ bytes }) => Queue.offer(extended, bytes),
        Eof: () => closeOutputs,
        Close: () => Effect.andThen(closeOutputs, failChannel(SshError.of({ _tag: 'Protocol', detail: 'close' }, subject)())),
        ExitStatus: ({ code }) => Deferred.succeed(status, code),
        ExitSignal: ({ signal }) => Deferred.fail(status, SshError.of({ _tag: 'Signal', signal }, subject)()),
        Request: ({ reply: wantReply }) =>
            wantReply
                ? Effect.gen(function* () {
                      const confirmed = yield* Deferred.poll(confirmOpen);
                      const { remote } = yield* Option.isSome(confirmed) ? confirmed.value : SshError.of({ _tag: 'Protocol', detail: 'request before open' }, subject)();
                      yield* send(ssh.message.failure, remote);
                  })
                : Effect.void,
        Reply: ({ ok }) => Queue.offer(replies, ok),
    });
    yield* Stream.unfold(new Uint8Array(), readFrame(pull, subject)).pipe(
        Stream.mapEffect((frame) => decodeChannel(frame, subject)),
        Stream.takeUntil(Predicate.or(ChannelMessage.$is('Close'), ChannelMessage.$is('OpenFailure'))),
        Stream.runForEach(dispatch),
        Effect.catch((error) => failChannel(Socket.isSocketError(error) ? unreachable(error) : error)),
        Effect.forkScoped,
    );
    yield* send(ssh.message.open, kind, 0, ssh.window, ssh.packet, ...fields);
    const { remote, packet } = yield* Deferred.await(confirmOpen);
    const credit = Effect.fnUntraced(function* ({ length }: Uint8Array) {
        const due = yield* Ref.modify(windowDelta, (total) => (total + length >= ssh.window / 2 ? [total + length, 0] : [0, total + length]));
        yield* due > 0 ? Effect.ignore(send(ssh.message.windowAdjust, remote, due)) : Effect.void;
    });
    const reserve = (need: number) =>
        Effect.tx(
            Effect.gen(function* () {
                const available = yield* Effect.fromResult(yield* TxRef.get(windowBytes));
                const size = Math.min(available, need, packet);
                yield* size === 0 ? Effect.txRetry : TxRef.set(windowBytes, Result.succeed(available - size));
                return size;
            }),
        );
    const transmit = (bytes: Uint8Array): Effect.Effect<void, SshError> => (bytes.length === 0 ? Effect.void : Effect.flatMap(reserve(bytes.length), (size) => Effect.andThen(send(ssh.message.data, remote, bytes.subarray(0, size)), transmit(bytes.subarray(size)))));
    return {
        request: (name: string, ...body: readonly Field[]) => send(ssh.message.request, remote, name, true, ...body),
        awaitReply: (detail: string) => Effect.filterOrFail(Queue.take(replies), Function.identity, Function.constant(SshError.of({ _tag: 'Refused', detail }, subject)())),
        transmit,
        status,
        eof: send(ssh.message.eof, remote),
        signal: send(ssh.message.request, remote, 'signal', false, 'TERM'),
        stdout: Stream.tap(Stream.fromQueue(data), credit),
        stderr: Stream.tap(Stream.fromQueue(extended), credit),
    };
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
    exec: Effect.fn('Mux.exec')(function* <E = never, R = never>(
        control: string,
        subject: string,
        words: Array.NonEmptyReadonlyArray<CommandLine.Word>,
        options?: { readonly format?: CommandLine.Format | undefined; readonly env?: ChildProcess.CommandOptions['env']; readonly stdin?: Stream.Stream<Uint8Array, E, R> | undefined; readonly timeout?: Duration.Input | undefined },
    ) {
        const line = yield* Effect.fromResult(CommandLine.join(words, { format: options?.format ?? 'posix' }));
        const env = Record.toEntries(options?.env ?? {}).flatMap(([name, value]) => (value === undefined ? [] : ([[name, Predicate.isString(value) ? value : Redacted.value(value)]] as const)));
        const channel = yield* acquireScoped(
            withTimeout(
                openChannel(control, subject, 'session', []).pipe(
                    Effect.tap((session) => Effect.all([Effect.forEach(env, ([name, value]) => session.request('env', name, value), { discard: true }), Effect.forEach(env, ([name]) => session.awaitReply(`env ${name}`), { discard: true }), session.request('exec', line), session.awaitReply('exec')], { discard: true })),
                ),
                subject,
                options?.timeout ?? Duration.infinity,
            ),
        );
        yield* Effect.addFinalizer(() => Effect.ignore(Effect.when(channel.signal, Effect.map(Deferred.isDone(channel.status), Boolean.not))));
        const stdin = Stream.mapError(options?.stdin ?? Stream.empty, (error) => ({ error }));
        const stdinPump = yield* Stream.runForEach(stdin, channel.transmit).pipe(
            Effect.andThen(channel.eof),
            Effect.catchTag('SshError', Function.constant(Effect.void)),
            Effect.mapError(({ error }) => error),
            Effect.forkScoped,
        );
        return { stdout: channel.stdout, stderr: channel.stderr, exit: Effect.raceFirst(Deferred.await(channel.status), Effect.andThen(Fiber.join(stdinPump), Effect.never)) };
    }),
    dial: Effect.fn('Mux.dial')(function* (control: string, subject: string, target: Address.HostPort | NetAddress.UnixPathAddress, timeout: Duration.Input = Duration.infinity) {
        const [kind, ...fields] = Match.valueTags(target, {
            HostPort: ({ host, port }) => ['direct-tcpip', Address.formatHost(host), port, ...ssh.origin] as const,
            UnixPathAddress: ({ path }) => ['direct-streamlocal@openssh.com', path, ...ssh.origin] as const,
        });
        const channel = yield* acquireScoped(withTimeout(openChannel(control, subject, kind, fields), subject, timeout));
        const pull = yield* Stream.toPull(channel.stdout);
        const write = (chunk: Uint8Array | string | Socket.CloseEvent) => Effect.mapError(Socket.isCloseEvent(chunk) ? channel.eof : channel.transmit(Predicate.isString(chunk) ? encoder.encode(chunk) : chunk), (cause) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) }));
        return Socket.make({
            reader: Effect.succeed({
                pull: Effect.mapError(pull, (error) => Socket.SocketError.make({ reason: Cause.isDone(error) ? Socket.SocketCloseError.make({ code: 1000 }) : Socket.SocketReadError.make({ cause: error }) })),
                upgrade: Socket.SocketUpgradeError.unsupported,
            }),
            writer: Effect.acquireRelease(Effect.succeed({ write, writeAll: (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.forEach(chunks, write, { discard: true }) }), () => Effect.ignore(channel.eof)),
        });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mux };
