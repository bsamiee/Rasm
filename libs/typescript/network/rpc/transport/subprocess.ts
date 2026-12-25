import { Bytes, ByteSize, Cause, type Duration, Effect, Fiber, flow, Function, Layer, Logger, MutableRef, PlatformError, Ref, Schedule, type Scope, Stdio, Stream, String } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { RpcClient } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { makeSocketProtocol } from '#/transport/socket-protocol';

// --- [VALUES] --------------------------------------------------------------------------

const decoder = new TextDecoder();
const brokenPipe = PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin', syscall: 'write', description: 'broken pipe: subprocess stdin closed' });

// --- [TYPES] ---------------------------------------------------------------------------

type Handle = Pick<ChildProcessSpawner.ChildProcessHandle, 'stdin' | 'stdout'> & Partial<Pick<ChildProcessSpawner.ChildProcessHandle, 'stderr' | 'exitCode'>>;
interface StderrOptions {
    readonly onStderr?: ((chunk: Uint8Array) => Effect.Effect<void>) | undefined;
    readonly stderrTail?: ByteSize.Input | undefined;
    readonly stderrDrainTimeout?: Duration.Input | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const openProcess = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, { onStderr = () => Effect.void, stderrTail = '4 KiB', stderrDrainTimeout = '50 millis' }: StderrOptions) {
    const limit = ByteSize.toNumberUnsafe(ByteSize.fromInputUnsafe(stderrTail));
    const { stdin, stdout, stderr = Stream.empty, exitCode = Effect.succeed(ChildProcessSpawner.ExitCode(0)) } = yield* Effect.mapError(spawn, openError);
    const tail = yield* Ref.make(new Uint8Array());
    const drained = yield* stderr.pipe(
        Stream.tap((chunk) =>
            Ref.update(tail, (held) => {
                const joined = Bytes.concat([held, chunk]);
                return joined.slice(Math.max(0, joined.length - limit));
            }),
        ),
        Stream.runForEach((chunk) => Effect.suspend(() => onStderr(chunk)).pipe(Effect.ignoreCause({ log: 'Unhandled', message: 'Subprocess onStderr failed' }))),
        Effect.ignoreCause,
        Effect.forkScoped({ startImmediately: true }),
    );
    const input = MutableRef.make<TransformStreamDefaultController<Uint8Array> | undefined>(undefined);
    const { readable, writable } = new TransformStream<Uint8Array, Uint8Array>({
        start: (controller) => {
            MutableRef.set(input, controller);
        },
    });
    const refuseInput = (cause: unknown) => Effect.sync(() => MutableRef.get(input)?.error(cause));
    yield* Stream.fromReadableStream({ evaluate: () => readable, onError: Function.identity }).pipe(Stream.run(stdin), Effect.matchCauseEffect({ onFailure: flow(Cause.squash, refuseInput), onSuccess: () => refuseInput(brokenPipe) }), Effect.forkScoped({ startImmediately: true }));
    yield* Effect.addFinalizer(() => refuseInput(closeError(1000)));
    const failed = (status: string) =>
        Fiber.await(drained).pipe(
            Effect.timeoutOption(stderrDrainTimeout),
            Effect.andThen(Ref.get(tail)),
            Effect.map((bytes) =>
                decoder
                    .decode(bytes)
                    .replace(/^\u{FFFD}+/v, '')
                    .trim(),
            ),
            Effect.flatMap((written) => closeError(1006, [status, written].filter(String.isNonEmpty).join(': '))),
        );
    const exited = exitCode.pipe(Effect.matchEffect({ onFailure: ({ message }) => failed(message), onSuccess: (code) => (code === 0 ? closeError(1000) : failed(`exit code ${code}`)) }), Effect.tapError(refuseInput));
    return { writable, readable: yield* stdout.pipe(Stream.concat(Stream.fromEffect(exited)), Stream.toReadableStreamEffect()) };
});

const mapErrors = ({ reader, writer }: Socket.Socket, map: (error: Socket.SocketError) => Socket.SocketError) =>
    Socket.make({ reader: Effect.map(reader, ({ pull, upgrade }) => ({ upgrade, pull: Effect.mapError(pull, map) })), writer: Effect.map(writer, ({ write, writeAll }) => ({ write: flow(write, Effect.mapError(map)), writeAll: flow(writeAll, Effect.mapError(map)) })) });

const make = <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options: StderrOptions = {}): Effect.Effect<Socket.Socket, never, Exclude<R, Scope.Scope>> =>
    openProcess(spawn, options).pipe(
        Socket.fromTransformStream,
        Effect.map((socket) => mapErrors(socket, (error) => ('cause' in error.reason && Socket.isSocketError(error.reason.cause) ? error.reason.cause : error))),
    );

const makeProtocol = Effect.fnUntraced(function* <E, R>(
    spawn: Effect.Effect<Handle, E, R | Scope.Scope>,
    {
        onStderr,
        stderrTail,
        stderrDrainTimeout,
        retryPolicy = Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('5 seconds')]).pipe(
            Schedule.setInputType<Socket.SocketError>(),
            Schedule.while(({ input }) => input.reason._tag !== 'SocketOpenError'),
        ),
        ...options
    }: StderrOptions & NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]> = {},
) {
    const [{ reader, writer }, answered] = yield* Effect.all([make(spawn, { onStderr, stderrTail, stderrDrainTimeout }), Ref.make(false)]);
    const answering = answered.pipe(
        Ref.set(false),
        Effect.andThen(reader),
        Effect.map(({ pull, upgrade }) => ({ upgrade, pull: Effect.tap(pull, (frames) => Ref.update(answered, (seen) => seen || frames.some((frame) => frame.length > 0))) })),
    );
    const { protocol } = yield* makeSocketProtocol(
        mapErrors(Socket.make({ reader: answering, writer }), (error) => (Ref.getUnsafe(answered) || error.reason._tag === 'SocketWriteError' ? error : openError(error))),
        { ...options, retryPolicy },
    );
    return protocol;
});

const Subprocess = {
    make,
    layer: <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: StderrOptions) => Layer.effect(Socket.Socket, make(spawn, options)),
    layerStdio: Layer.effect(
        Socket.Socket,
        Stdio.Stdio.use((io) => make(Effect.succeed({ stdin: io.stdout(), stdout: io.stdin }))),
    ).pipe(Layer.merge(Layer.succeed(Logger.LogToStderr, true))),
    makeProtocol,
    layerProtocol: <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: Parameters<typeof makeProtocol>[1]) => Layer.effect(RpcClient.Protocol, makeProtocol(spawn, options)),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subprocess };
