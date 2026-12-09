import { Array, Boolean, Bytes, Cause, Context, Deferred, Duration, Effect, Fiber, Function, Layer, Match, MutableRef, Option, PlatformError, Predicate, Queue, Ref, Result, Schedule, Schema, Scope, Stdio, Stream, String, Struct, TxRef } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { RpcClient } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

type Handle = Pick<ChildProcessSpawner.ChildProcessHandle, 'stdin' | 'stdout'> & {
    readonly stderr?: ChildProcessSpawner.ChildProcessHandle['stderr'] | undefined;
    readonly exitCode?: ChildProcessSpawner.ChildProcessHandle['exitCode'] | undefined;
};
interface SocketOptions {
    readonly onStderr?: ((chunk: Uint8Array) => Effect.Effect<void>) | undefined;
    readonly stderrTailBytes?: number | undefined;
    readonly stderrDrainTimeout?: Duration.Input | undefined;
}
type ProtocolOptions = NonNullable<Parameters<typeof RpcClient.makeProtocolSocket>[0]> & SocketOptions;
interface ActiveProcess {
    readonly outgoing: Queue.Queue<Uint8Array, Cause.Done>;
    readonly close: (error: Socket.SocketError) => Effect.Effect<void>;
    readonly writeFailure: Effect.Effect<never, Socket.SocketError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();
const EMPTY_BYTES: Uint8Array = new Uint8Array();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? ENCODER.encode(chunk) : chunk);
const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const openProcess = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, { onStderr, stderrTailBytes = 4096, stderrDrainTimeout = Duration.millis(50) }: SocketOptions, active: TxRef.TxRef<ActiveProcess | undefined>) {
    const tailLimit = Math.max(0, Math.floor(stderrTailBytes));
    const { stdin, stdout, stderr, exitCode } = yield* Effect.mapError(spawn, openError);
    const [outgoing, closed, stdinError, tail, scope] = yield* Effect.all([Queue.bounded<Uint8Array, Cause.Done>(0), Deferred.make<never, Socket.SocketError>(), Ref.make(Option.none<Cause.Cause<unknown>>()), Ref.make(EMPTY_BYTES), Effect.scope]);
    const close = (error: Socket.SocketError) => Deferred.fail(closed, error).pipe(Effect.andThen(Queue.end(outgoing)), Effect.asVoid);
    yield* Stream.fromQueue(outgoing).pipe(
        Stream.run(stdin),
        Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Ref.set(stdinError, Option.some(cause))),
        Effect.ignoreCause,
        Effect.ensuring(Queue.shutdown(outgoing)),
        Effect.forkScoped({ startImmediately: true }),
    );
    const drained = yield* (stderr ?? Stream.empty).pipe(
        tailLimit > 0 ? Stream.tap((chunk) => Ref.update(tail, (held) => Bytes.concat([held, chunk]).slice(-tailLimit))) : Function.identity,
        onStderr === undefined ? Stream.runDrain : Stream.runForEach((chunk) => Effect.suspend(() => onStderr(chunk)).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: 'Subprocess onStderr failed' })))),
        Effect.ignoreCause,
        Effect.forkScoped({ startImmediately: true }),
    );
    const failure = (label: string) =>
        Fiber.await(drained).pipe(
            Effect.timeoutOption(Duration.fromInputUnsafe(stderrDrainTimeout)),
            Effect.when(Effect.succeed(tailLimit > 0)),
            Effect.andThen(Ref.get(tail)),
            Effect.map((bytes) =>
                closeError(
                    1006,
                    [
                        label,
                        new TextDecoder()
                            .decode(bytes)
                            .replace(/^\uFFFD+/u, '')
                            .trim(),
                    ]
                        .filter(String.isNonEmpty)
                        .join(': '),
                ),
            ),
        );
    const exited = yield* (exitCode ?? Effect.succeed(ChildProcessSpawner.ExitCode(0))).pipe(
        Effect.matchCauseEffect({
            onSuccess: (code) => (code === 0 ? Effect.succeed(closeError(1000)) : failure(`exit code ${code}`)),
            onFailure: (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons<never>(cause.reasons.filter(Cause.isInterruptReason))) : failure(cause.pipe(Cause.findErrorOption, Option.filter(Error.isError), Option.match({ onNone: () => Cause.pretty(cause), onSome: Struct.get('message') })))),
        }),
        Effect.forkScoped({ startImmediately: true }),
    );
    const read = yield* stdout.pipe(Stream.interruptWhen(closed.pipe(Deferred.await, Effect.ignore)), Stream.toPull);
    const entry: ActiveProcess = {
        outgoing,
        close,
        writeFailure: Ref.get(stdinError).pipe(
            Effect.flatMap(
                Option.match({
                    onSome: (cause) => cause.pipe(Cause.squash, Effect.succeed<unknown>),
                    onNone: () =>
                        Deferred.poll(closed).pipe(
                            Effect.flatMap(
                                Option.match({
                                    onSome: Effect.flip,
                                    onNone: () => Effect.succeed<unknown>(PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin', syscall: 'write', description: 'broken pipe: subprocess stdin closed' })),
                                }),
                            ),
                        ),
                }),
            ),
            Effect.flatMap((cause) => Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) })),
        ),
    };
    yield* Scope.addFinalizer(scope, TxRef.update(active, (held) => (held === entry ? undefined : held)).pipe(Effect.andThen(close(closeError(1006)))));
    yield* TxRef.set(active, entry);
    return {
        pull: read.pipe(
            Effect.catchCause((cause) =>
                Deferred.poll(closed).pipe(
                    Effect.flatMap(
                        Option.match({
                            onSome: Function.identity,
                            onNone: () =>
                                cause.pipe(
                                    Cause.findError,
                                    Result.match({
                                        onFailure: Effect.failCause,
                                        onSuccess: (error) => (Cause.isDone(error) ? Effect.raceFirst(exited.pipe(Fiber.join, Effect.flatten), Deferred.await(closed)) : Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) })),
                                    }),
                                ),
                        }),
                    ),
                ),
            ),
        ),
        upgrade: Socket.SocketUpgradeError.unsupported,
    };
});

const socket = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: SocketOptions) {
    const [services, active] = yield* Effect.all([Effect.context<R>(), TxRef.make<ActiveProcess | undefined>(undefined)]);
    const captured = Context.makeUnsafe<R>(services.pipe(Context.omit(Scope.Scope)).mapUnsafe);
    const current = TxRef.get(active).pipe(Effect.filterOrElse(Predicate.isNotUndefined, Function.constant(Effect.txRetry)), Effect.tx);
    return Socket.make({
        reader: openProcess(spawn, options ?? {}, active).pipe(Effect.updateContext((context: Context.Context<Scope.Scope>) => Context.merge(captured, context))),
        writer: Effect.acquireRelease(
            Effect.succeed({
                write: (chunk: Uint8Array | string | Socket.CloseEvent) =>
                    Effect.flatMap(current, (held) =>
                        Match.value(chunk).pipe(
                            Match.when(Socket.isCloseEvent, (event) => held.close(closeError(event.code, event.reason))),
                            Match.orElse((data) => held.writeFailure.pipe(Effect.when(Queue.offer(held.outgoing, encodeChunk(data)).pipe(Effect.map(Boolean.not))), Effect.asVoid)),
                        ),
                    ),
                writeAll: (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.flatMap(current, (held) => held.writeFailure.pipe(Effect.when(Queue.offerAll(held.outgoing, chunks.map(encodeChunk)).pipe(Effect.map(Array.isReadonlyArrayNonEmpty))), Effect.asVoid)),
            }),
            Function.constant(
                Effect.flatMap(TxRef.get(active), (held) =>
                    Option.fromUndefinedOr(held).pipe(
                        Option.map(({ outgoing }) => Queue.end(outgoing)),
                        Effect.transposeOption,
                    ),
                ),
            ),
        ),
    });
});

const stdio = Stdio.Stdio.use((io) => socket(Effect.succeed({ stdin: io.stdout(), stdout: io.stdin })));

const makeProtocol = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: ProtocolOptions) {
    const { onStderr, stderrTailBytes, stderrDrainTimeout, ...socketOptions } = options ?? {};
    const [channel, terminal, scope] = yield* Effect.all([socket(spawn, { onStderr, stderrTailBytes, stderrDrainTimeout }), Deferred.make<never, Socket.SocketError>(), Effect.scope]);
    yield* Scope.addFinalizer(scope, Deferred.fail(terminal, closeError(1006)).pipe(Effect.asVoid));
    const reader: Socket.Socket['reader'] = Effect.map(channel.reader, ({ pull, upgrade }) => {
        const answered = MutableRef.make(false);
        return {
            upgrade,
            pull: pull.pipe(
                Effect.mapBoth({
                    onSuccess: (chunks) => {
                        MutableRef.set(answered, MutableRef.get(answered) || chunks.some((chunk) => chunk.length > 0));
                        return chunks;
                    },
                    onFailure: (error) => (MutableRef.get(answered) || Schema.is(Socket.SocketOpenError)(error.reason) ? error : openError(error)),
                }),
            ),
        };
    });
    const writer = Effect.map(channel.writer, ({ write, writeAll }) => ({
        write: (chunk: Uint8Array | string | Socket.CloseEvent) => terminal.pipe(Deferred.await, Effect.raceFirst(write(chunk))),
        writeAll: (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => terminal.pipe(Deferred.await, Effect.raceFirst(writeAll(chunks))),
    }));
    const retryPolicy = (
        socketOptions.retryPolicy ??
        Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('5 seconds')]).pipe(
            Schedule.setInputType<Socket.SocketError>(),
            Schedule.while(({ input }) => !Schema.is(Socket.SocketOpenError)(input.reason)),
        )
    ).pipe(
        Schedule.toStep,
        Effect.map((step) => (now: number, input: Socket.SocketError) => step(now, input).pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), Function.constant(Deferred.fail(terminal, input))))),
        Schedule.fromStep,
    );
    return yield* RpcClient.makeProtocolSocket({ ...socketOptions, pingInterval: socketOptions.pingInterval ?? Duration.infinity, retryPolicy }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader, writer })));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Subprocess = {
    socket,
    stdio,
    makeProtocol,
    layerProtocol: <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: ProtocolOptions) => Layer.effect(RpcClient.Protocol, makeProtocol(spawn, options)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subprocess };
