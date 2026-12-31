import { Bytes, ByteSize, Cause, Data, type Duration, Effect, Fiber, flow, Function, Layer, Logger, MutableRef, PlatformError, Ref, Schedule, type Scope, Stdio, Stream, String } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { RpcClient, type RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { makeSocketProtocol } from '#/transport/make-socket-protocol';

// --- [VALUES] --------------------------------------------------------------------------

const brokenPipe = PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin', syscall: 'write', description: 'broken pipe: child process stdin closed' });

const decoder = new TextDecoder();

const restartPolicy = Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('5 seconds')]).pipe(
    Schedule.setInputType<Socket.SocketError>(),
    Schedule.while(({ input }) => input.reason._tag !== 'SocketOpenError'),
);

// --- [TYPES] ---------------------------------------------------------------------------

type ProtocolOptions = Parameters<typeof makeSocketProtocol>[1];

class ChildProcessTransport<E, R> extends Data.Class<{
    readonly spawn: Effect.Effect<Pick<ChildProcessSpawner.ChildProcessHandle, 'stdin' | 'stdout'> & Partial<Pick<ChildProcessSpawner.ChildProcessHandle, 'stderr' | 'exitCode'>>, E, R | Scope.Scope>;
    readonly onStderr?: ((chunk: Uint8Array) => Effect.Effect<void>) | undefined;
    readonly stderrTail?: ByteSize.Input | undefined;
    readonly stderrDrainTimeout?: Duration.Input | undefined;
}> {
    static readonly layerStdio: Layer.Layer<Socket.Socket, never, Stdio.Stdio> = Layer.merge(
        Layer.effect(
            Socket.Socket,
            Stdio.Stdio.use((io) => new ChildProcessTransport({ spawn: Effect.succeed({ stdin: io.stdout(), stdout: io.stdin }) }).make()),
        ),
        Layer.succeed(Logger.LogToStderr, true),
    );

    make(): Effect.Effect<Socket.Socket, never, Exclude<R, Scope.Scope>> {
        return this.#socket();
    }

    layer(): Layer.Layer<Socket.Socket, never, Exclude<R, Scope.Scope>> {
        return Layer.effect(Socket.Socket, this.make());
    }

    makeProtocol({ retryPolicy = restartPolicy, ...options }: ProtocolOptions = {}): Effect.Effect<RpcClient.Protocol['Service'], never, RpcSerialization.RpcSerialization | Scope.Scope | Exclude<R, Scope.Scope>> {
        return Ref.make(false).pipe(
            Effect.flatMap((hasOutput) => this.#socket(hasOutput)),
            Effect.flatMap((socket) => makeSocketProtocol(socket, { ...options, retryPolicy })),
            Effect.map(({ protocol }) => protocol),
        );
    }

    layerProtocol(options?: ProtocolOptions): Layer.Layer<RpcClient.Protocol, never, RpcSerialization.RpcSerialization | Exclude<R, Scope.Scope>> {
        return Layer.effect(RpcClient.Protocol, this.makeProtocol(options));
    }

    #socket(hasOutput?: Ref.Ref<boolean>): Effect.Effect<Socket.Socket, never, Exclude<R, Scope.Scope>> {
        const tracksOutput = hasOutput !== undefined;
        const unwrap = Effect.mapError((failure: Socket.SocketError) => {
            const error = 'cause' in failure.reason && Socket.isSocketError(failure.reason.cause) ? failure.reason.cause : failure;
            return tracksOutput && !Ref.getUnsafe(hasOutput) && error.reason._tag !== 'SocketWriteError' ? openError(error) : error;
        });
        return openProcess(this).pipe(
            Socket.fromTransformStream,
            Effect.map(({ reader, writer }) =>
                Socket.make({
                    reader: Effect.map(tracksOutput ? Effect.andThen(Ref.set(hasOutput, false), reader) : reader, ({ pull, upgrade }) => ({ upgrade, pull: tracksOutput ? Effect.tap(unwrap(pull), (frames) => Ref.update(hasOutput, (seen) => seen || frames.some((frame) => frame.length > 0))) : unwrap(pull) })),
                    writer: Effect.map(writer, ({ write, writeAll }) => ({ write: flow(write, unwrap), writeAll: flow(writeAll, unwrap) })),
                }),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const openProcess = Effect.fnUntraced(function* <E, R>({ spawn, onStderr = () => Effect.void, stderrTail = '4 KiB', stderrDrainTimeout = '50 millis' }: ChildProcessTransport<E, R>) {
    const limit = ByteSize.toNumberUnsafe(ByteSize.fromInputUnsafe(stderrTail));
    const { stdin, stdout, stderr = Stream.empty, exitCode = Effect.succeed(ChildProcessSpawner.ExitCode(0)) } = yield* Effect.mapError(spawn, openError);
    const tail = yield* Ref.make(new Uint8Array());
    const stderrFiber = yield* stderr.pipe(
        Stream.tap((chunk) => Ref.update(tail, (previous) => (limit === 0 ? previous : Bytes.concat([previous, chunk]).slice(-limit)))),
        Stream.runForEach((chunk) => Effect.suspend(() => onStderr(chunk)).pipe(Effect.ignoreCause({ log: 'Unhandled', message: 'ChildProcessTransport onStderr failed' }))),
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
    const closeWithStderr = (status: string) =>
        Fiber.await(stderrFiber).pipe(
            Effect.timeoutOption(stderrDrainTimeout),
            Effect.andThen(Ref.get(tail)),
            Effect.map((bytes) =>
                decoder
                    .decode(bytes)
                    .replace(/^\u{FFFD}+/v, '')
                    .trim(),
            ),
            Effect.flatMap((stderrText) => closeError(1006, [status, stderrText].filter(String.isNonEmpty).join(': '))),
        );
    const closeOnExit = exitCode.pipe(Effect.matchEffect({ onFailure: ({ message }) => closeWithStderr(message), onSuccess: (code) => (code === 0 ? closeError(1000) : closeWithStderr(`exit code ${code}`)) }), Effect.tapError(refuseInput));
    return { writable, readable: yield* stdout.pipe(Stream.concat(Stream.fromEffect(closeOnExit)), Stream.toReadableStreamEffect()) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChildProcessTransport };
