import * as NodeSocket from '@effect/platform-node/NodeSocket';
import { ATTR_NETWORK_TRANSPORT, ATTR_SERVER_ADDRESS } from '@opentelemetry/semantic-conventions';
import { SshReader } from '@peculiar/ssh';
import { Array, Cause, Data, Duration, Effect, Function, Match, Option, Predicate, Result, Stream, Struct } from 'effect';
import * as Net from 'effect/net';
import { CommandLine } from 'effect/process';
import { Socket } from 'effect/socket';
import { Channel } from '#/channel';
import { SshError } from '#/error';
import { Forward } from '#/forward';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = Parameters<typeof Channel.packFrame>[1][number];
type SessionOptions<E = never, R = never> = NonNullable<Parameters<typeof Channel.configureSession>[2]> & {
    readonly stdin?: 'pipe' | Stream.Stream<Uint8Array, E, R> | undefined;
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const mux = {
    version: 4,
    id: 0,
    streamlocal: 0xff_ff_ff_fe,
    forward: { Local: 1, Remote: 2, Dynamic: 3 },
    request: { hello: 0x00_00_00_01, alive: 0x10_00_00_04, terminate: 0x10_00_00_05, open: 0x10_00_00_06, close: 0x10_00_00_07, stop: 0x10_00_00_09, proxy: 0x10_00_00_0f, info: 0x20_00_00_01 },
    reply: { ok: 0x80_00_00_01, denied: 0x80_00_00_02, failure: 0x80_00_00_03, alive: 0x80_00_00_05, remotePort: 0x80_00_00_07, proxy: 0x80_00_00_0f, extInfo: 0x90_00_00_01 },
} as const;
const encoder = new TextEncoder();

// --- [MODELS] --------------------------------------------------------------------------

const MuxReply = Data.taggedEnum<MuxReply>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEndpoint = (endpoint: Net.Host.HostPort | Net.NetAddress.UnixPathAddress) =>
    Match.valueTags(endpoint, {
        HostPort: ({ host, port }) => [Net.Host.formatHost(host), port] as const,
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

const connect = Effect.fnUntraced(
    function* (control: string, subject: string, _timeout: Duration.Input, type: number, ...body: readonly (number | string)[]) {
        const protocol = (detail: string) => SshError.of({ _tag: 'Protocol', detail }, subject)();
        yield* Effect.annotateCurrentSpan({ [ATTR_SERVER_ADDRESS]: subject, [ATTR_NETWORK_TRANSPORT]: 'unix' });
        const raw = yield* NodeSocket.makeNet({ path: control });
        const pull = yield* Socket.readerBytes(raw);
        const writer = yield* raw.writer;
        const nextFrame = Channel.readFrame(pull, subject);
        yield* writer.write(Channel.packFrame([], [mux.request.hello, mux.version]));
        const [hello, buffer] = yield* nextFrame(new Uint8Array());
        yield* hello.length >= 8 ? Effect.void : protocol(`hello length ${hello.length}`);
        const helloReader = new SshReader(hello);
        const [helloType, helloVersion] = [helloReader.readUint32(), helloReader.readUint32()];
        yield* helloType === mux.request.hello && helloVersion === mux.version ? Effect.void : protocol(`hello 0x${helloType.toString(16).padStart(8, '0')} version ${helloVersion}`);
        yield* writer.write(Channel.packFrame([], [type, mux.id, ...body]));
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

const openProxy = (control: string, subject: string, timeout: Duration.Input = Duration.infinity) =>
    connect(control, subject, timeout, mux.request.proxy).pipe(
        Effect.filterOrFail(
            ({ reply }) => MuxReply.$is('Proxy')(reply),
            ({ reply }) => reject(subject, reply),
        ),
    );

const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk);
const writeSocketError = (cause: SshError) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
const readSocketError = (error: SshError | Cause.Done) => Socket.SocketError.make({ reason: Cause.isDone(error) ? Socket.SocketCloseError.make({ code: 1000 }) : Socket.SocketReadError.make({ cause: error }) });

const expectReply = <R extends MuxReply>(control: string, subject: string, timeout: Duration.Input, type: number, guard: Predicate.Refinement<MuxReply, R>, body: readonly (number | string)[] = []) => controlReply(control, subject, timeout, type, body).pipe(Effect.filterOrFail(guard, (reply) => reject(subject, reply)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Mux = {
    scoped: Channel.scoped,
    withTimeout: Channel.withTimeout,
    readLengthBytes: Channel.readLengthBytes,
    check: Effect.fn('Mux.check')((control: string, subject: string, timeout: Duration.Input = Duration.infinity) =>
        expectReply(control, subject, timeout, mux.request.alive, MuxReply.$is('Alive')).pipe(
            Effect.map(({ pid }) => Option.some(pid)),
            Effect.catchReason('SshError', 'Unreachable', Function.constant(Effect.succeed(Option.none<number>()))),
        ),
    ),
    terminate: Effect.fn('Mux.terminate')((control: string, subject: string, timeout: Duration.Input = Duration.infinity) => Effect.asVoid(expectReply(control, subject, timeout, mux.request.terminate, Predicate.or(MuxReply.$is('Ok'), MuxReply.$is('Closed'))))),
    stop: Effect.fn('Mux.stop')((control: string, subject: string, timeout: Duration.Input = Duration.infinity) => Effect.asVoid(expectReply(control, subject, timeout, mux.request.stop, MuxReply.$is('Ok')))),
    forward: Effect.fn('Mux.forward')(function* (control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) {
        const reply = yield* controlReply(control, subject, timeout, mux.request.open, encodeForward(forward));
        const allocateRemotePort = Effect.fnUntraced(function* (remote: Extract<Forward, { readonly _tag: 'Remote' }>, hostPort: Net.Host.HostPort) {
            const allocated = yield* Effect.filterOrFail(Effect.succeed(reply), MuxReply.$is('RemotePort'), (other) => reject(subject, other));
            const bind = yield* Net.Host.hostPort(hostPort.host, allocated.port).pipe(
                Result.filterOrFail(({ port }) => port > 0, Function.constUndefined),
                Result.mapError(SshError.of({ _tag: 'Protocol', detail: `remote port ${allocated.port}` }, subject)),
                Effect.fromResult,
            );
            return Forward.cases.Remote.make({ bind, connect: remote.connect });
        });
        const defaultReply = MuxReply.$is('Ok')(reply) ? Effect.succeed(forward) : reject(subject, reply);
        return yield* Forward.guards.Remote(forward) && Net.Host.isHostPort(forward.bind) && forward.bind.port === 0 ? allocateRemotePort(forward, forward.bind) : defaultReply;
    }),
    cancel: Effect.fn('Mux.cancel')((control: string, subject: string, forward: Forward, timeout: Duration.Input = Duration.infinity) => Effect.asVoid(expectReply(control, subject, timeout, mux.request.close, MuxReply.$is('Ok'), encodeForward(forward)))),
    info: Effect.fn('Mux.info')((control: string, subject: string, name: 'connection' | 'channels', timeout: Duration.Input = Duration.infinity) => Effect.map(expectReply(control, subject, timeout, mux.request.info, MuxReply.$is('ExtInfo'), [name]), Struct.get('message'))),
    proxy: Effect.fn('Mux.proxy')(function* (control: string, subject: string, timeout: Duration.Input = Duration.infinity) {
        const { rest, pull, rawWriter } = yield* openProxy(control, subject, timeout);
        return Socket.make({ reader: Channel.makeScopedReader(pull, rest), writer: rawWriter });
    }, Channel.scoped),
    exec: Effect.fn('Mux.exec')(function* <E = never, R = never>(control: string, subject: string, words: Array.NonEmptyReadonlyArray<CommandLine.Word>, options?: SessionOptions<E, R> & { readonly format?: CommandLine.Format | undefined; readonly closeSignal?: boolean | undefined }) {
        const line = yield* Effect.fromResult(CommandLine.join(words, { format: options?.format ?? 'posix' }));
        const channel = yield* Channel.configureSession(openProxy(control, subject), subject, options, 'exec', 'exec', line);
        return yield* Channel.buildSessionHandle(channel, options?.stdin, options?.closeSignal);
    }, Channel.scoped),
    shell: Effect.fn('Mux.shell')(function* <E = never, R = never>(control: string, subject: string, options?: SessionOptions<E, R>) {
        const channel = yield* Channel.configureSession(openProxy(control, subject), subject, options, 'shell', 'shell');
        return yield* Channel.buildSessionHandle(channel, options?.stdin ?? 'pipe');
    }, Channel.scoped),
    subsystem: Effect.fn('Mux.subsystem')(function* (control: string, subject: string, name: string, options?: { readonly maxFrame?: number | undefined; readonly timeout?: Duration.Input | undefined }) {
        const channel = yield* Channel.configureSession(openProxy(control, subject), subject, options, 'subsystem', `subsystem ${name}`, name);
        yield* Stream.runDrain(channel.stderr).pipe(Effect.ignore, Effect.forkScoped);
        const pull = yield* Stream.toPull(channel.stdout);
        const pullFrame = yield* Stream.toPull(Stream.unfold(new Uint8Array(), Channel.readFrame(pull, subject, options?.maxFrame, 1, name)));
        const nextFrame = Effect.mapBoth(pullFrame, {
            onSuccess: Array.headNonEmpty,
            onFailure: (error) => (Cause.isDone(error) ? SshError.of({ _tag: 'Unreachable', output: `${name} stream closed` }, subject)() : error),
        });
        return {
            nextFrame,
            send: (type: number, ...fields: readonly Field[]) => channel.transmit(Channel.packFrame([type], fields)),
        };
    }, Channel.scoped),
    dial: Effect.fn('Mux.dial')(function* (control: string, subject: string, target: Net.Host.HostPort | Net.NetAddress.UnixPathAddress, timeout: Duration.Input = Duration.infinity) {
        const [kind, ...fields] = Match.valueTags(target, {
            HostPort: ({ host, port }) => ['direct-tcpip', Net.Host.formatHost(host), port, ...Channel.origin] as const,
            UnixPathAddress: ({ path }) => ['direct-streamlocal@openssh.com', path, '', 0] as const,
        });
        const channel = yield* Channel.withTimeout(
            Effect.flatMap(openProxy(control, subject), (proxy) => Channel.open(proxy, subject, kind, fields, true)),
            subject,
            timeout,
        );
        const write = (chunk: Uint8Array | string | Socket.CloseEvent) =>
            Match.value(chunk).pipe(
                Match.when(Socket.isCloseEvent, (event) => Effect.mapError(event.code > 1000 ? Effect.ensuring(channel.eof, channel.close) : channel.eof, writeSocketError)),
                Match.orElse((data) => Effect.mapError(channel.transmit(encodeChunk(data)), writeSocketError)),
            );
        const writeAll = (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.mapError(channel.transmitAll(chunks.map(encodeChunk)), writeSocketError);
        const reader = channel.stdout.pipe(Stream.toPull, Effect.map(Effect.mapError(readSocketError)), Effect.flatMap(Channel.makeScopedReader));
        return Socket.make({
            reader,
            writer: Effect.acquireRelease(Effect.succeed({ write, writeAll }), () => Effect.ignore(channel.eof)),
        });
    }, Channel.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mux };
