import { Array, Bytes, Cause, Context, Deferred, Duration, Effect, Fiber, Function, Layer, Match, MutableRef, Option, Predicate, Queue, Ref, Result, Schedule, Schema, Scope, Stdio, Stream, TxRef } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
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
const DECODER = new TextDecoder('utf-8', { fatal: false });
const EMPTY_BYTES: Uint8Array = new Uint8Array();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? ENCODER.encode(chunk) : chunk);
const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const sliceUtf8Tail = (bytes: Uint8Array, limit: number): Uint8Array => {
    const tail = bytes.subarray(bytes.byteLength - limit);
    const offset = tail.findIndex((byte) => (byte & 0xc0) !== 0x80);
    return offset === -1 ? EMPTY_BYTES : tail.slice(offset);
};

const appendTail = (held: Uint8Array, chunk: Uint8Array, limit: number): Uint8Array => {
    const merge = () => {
        const combined = held.byteLength === 0 ? chunk : Bytes.concat([held, chunk]);
        return combined.byteLength > limit ? sliceUtf8Tail(combined, limit) : combined;
    };
    return limit <= 0 || chunk.byteLength === 0 ? held : merge();
};

const formatFailureReason = (base: string, tail: Uint8Array): string => {
    const text = DECODER.decode(tail).trim();
    return text.length > 0 ? `${base}: ${text}` : base;
};

const exitFailureLabel = (cause: Cause.Cause<unknown>): string => {
    const error = cause.pipe(Cause.findError, Result.getOrUndefined);
    return Error.isError(error) ? error.message : Cause.pretty(cause);
};

const startStderrCollector = (stderr: Handle['stderr'], tailLimit: number, drainTimeout: Duration.Duration, onStderr: SocketOptions['onStderr']) => {
    const tail = MutableRef.make(EMPTY_BYTES);
    return stderr === undefined
        ? Effect.succeed(Effect.succeed(EMPTY_BYTES))
        : stderr.pipe(
              tailLimit > 0 ? Stream.tap((chunk) => Effect.sync(() => MutableRef.update(tail, (held) => appendTail(held, chunk, tailLimit)))) : Function.identity,
              onStderr === undefined ? Stream.runDrain : Stream.runForEach((chunk) => Effect.suspend(() => onStderr(chunk)).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: 'Subprocess onStderr failed' })))),
              Effect.ignoreCause,
              Effect.forkScoped({ startImmediately: true }),
              Effect.map((fiber) => (tailLimit > 0 ? fiber.pipe(Fiber.await, Effect.timeoutOption(drainTimeout), Effect.andThen(Effect.sync(() => MutableRef.get(tail)))) : Effect.succeed(EMPTY_BYTES))),
          );
};

const startExitWatcher = (exitCode: NonNullable<Handle['exitCode']>, readStderrTail: Effect.Effect<Uint8Array>) =>
    exitCode.pipe(
        Effect.matchCauseEffect({
            onSuccess: (code) => (code === 0 ? Effect.succeed(closeError(1000)) : Effect.map(readStderrTail, (tail) => closeError(1006, formatFailureReason(`exit code ${code}`, tail)))),
            onFailure: (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.failCause(Cause.fromReasons<never>(cause.reasons.filter(Cause.isInterruptReason))) : Effect.map(readStderrTail, (tail) => closeError(1006, formatFailureReason(exitFailureLabel(cause), tail)))),
        }),
        Effect.forkScoped({ startImmediately: true }),
    );

const readWriteFailure = Effect.fnUntraced(function* (stdinError: Ref.Ref<Option.Option<Cause.Cause<unknown>>>, closed: Deferred.Deferred<never, Socket.SocketError>) {
    const failed = yield* Ref.get(stdinError);
    const cause = yield* Option.match(failed, {
        onSome: (err) => err.pipe(Cause.squash, Effect.succeed<unknown>),
        onNone: () => Deferred.poll(closed).pipe(Effect.flatMap(Option.match({ onSome: Effect.flip, onNone: () => Effect.succeed<unknown>(new Cause.NoSuchElementError('subprocess stdin closed')) }))),
    });
    return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
});

const mapPullCause = Effect.fnUntraced(function* (cause: Cause.Cause<unknown>, closed: Deferred.Deferred<never, Socket.SocketError>, exitFiber: Fiber.Fiber<Socket.SocketError> | undefined): Effect.fn.Return<never, Socket.SocketError> {
    return yield* Option.match(yield* Deferred.poll(closed), {
        onSome: Function.identity,
        onNone: () =>
            cause.pipe(
                Cause.findError,
                Result.match({
                    onFailure: (unhandled) => Effect.failCause(unhandled),
                    onSuccess: (error) => {
                        const exitFailure = exitFiber === undefined ? closeError(1000) : exitFiber.pipe(Fiber.join, Effect.flatten);
                        return Cause.isDone(error) ? Effect.raceFirst(exitFailure, Deferred.await(closed)) : Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: error }) });
                    },
                }),
            ),
    });
});

const offerChunk = (held: ActiveProcess, data: Uint8Array | string) => Queue.offer(held.outgoing, encodeChunk(data)).pipe(Effect.flatMap((offered) => (offered ? Effect.void : held.writeFailure)));

const openProcess = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, tailLimit: number, drainTimeout: Duration.Duration, onStderr: SocketOptions['onStderr'], active: TxRef.TxRef<ActiveProcess | undefined>) {
    const { stdin, stdout, stderr, exitCode } = yield* Effect.mapError(spawn, openError);
    const [outgoing, closed, stdinError, scope] = yield* Effect.all([Queue.bounded<Uint8Array, Cause.Done>(0), Deferred.make<never, Socket.SocketError>(), Ref.make(Option.none<Cause.Cause<unknown>>()), Effect.scope]);
    const close = (error: Socket.SocketError) => Deferred.fail(closed, error).pipe(Effect.andThen(Queue.end(outgoing)), Effect.asVoid);
    yield* Stream.fromQueue(outgoing).pipe(
        Stream.run(stdin),
        Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Ref.set(stdinError, Option.some(cause))),
        Effect.ignoreCause,
        Effect.ensuring(Queue.shutdown(outgoing)),
        Effect.forkScoped({ startImmediately: true }),
    );
    const readStderrTail = yield* startStderrCollector(stderr, tailLimit, drainTimeout, onStderr);
    const exitFiber = exitCode === undefined ? undefined : yield* startExitWatcher(exitCode, readStderrTail);
    const read = yield* stdout.pipe(Stream.interruptWhen(closed.pipe(Deferred.await, Effect.ignore)), Stream.toPull);
    const entry: ActiveProcess = { outgoing, close, writeFailure: readWriteFailure(stdinError, closed) };
    yield* Scope.addFinalizer(scope, TxRef.update(active, (held) => (held === entry ? undefined : held)).pipe(Effect.andThen(close(closeError(1006)))));
    yield* TxRef.set(active, entry);
    return {
        pull: read.pipe(Effect.catchCause((cause) => mapPullCause(cause, closed, exitFiber))),
        upgrade: Socket.SocketUpgradeError.unsupported,
    };
});

const socket = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: SocketOptions) {
    const rawLimit = options?.stderrTailBytes ?? 4096;
    const tailLimit = rawLimit > 0 ? Math.floor(rawLimit) : 0;
    const drainTimeout = options?.stderrDrainTimeout === undefined ? Duration.millis(50) : Duration.fromInputUnsafe(options.stderrDrainTimeout);
    const [services, active] = yield* Effect.all([Effect.context<R>(), TxRef.make<ActiveProcess | undefined>(undefined)]);
    const captured = Context.makeUnsafe<R>(services.pipe(Context.omit(Scope.Scope)).mapUnsafe);
    const reader = openProcess(spawn, tailLimit, drainTimeout, options?.onStderr, active).pipe(Effect.updateContext((context: Context.Context<Scope.Scope>) => Context.merge(captured, context)));
    const current = TxRef.get(active).pipe(Effect.filterOrElse(Predicate.isNotUndefined, Function.constant(Effect.txRetry)), Effect.tx);
    const write = Effect.fnUntraced(function* (chunk: Uint8Array | string | Socket.CloseEvent) {
        const held = yield* current;
        return yield* Match.value(chunk).pipe(
            Match.when(Socket.isCloseEvent, (event) => held.close(closeError(event.code, event.reason))),
            Match.orElse((data) => offerChunk(held, data)),
        );
    });
    const writeAll = Effect.fnUntraced(function* (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) {
        const held = yield* current;
        const remaining = yield* Queue.offerAll(held.outgoing, chunks.map(encodeChunk));
        return Array.isReadonlyArrayNonEmpty(remaining) ? yield* held.writeFailure : undefined;
    });
    const writer = Effect.acquireRelease(
        Effect.succeed({ write, writeAll }),
        Function.constant(
            TxRef.get(active).pipe(
                Effect.flatMap((held) => (held === undefined ? Effect.void : Queue.end(held.outgoing))),
                Effect.asVoid,
            ),
        ),
    );
    return Socket.make({ reader, writer });
});

const stdio = Stdio.Stdio.use((io) => socket(Effect.succeed({ stdin: io.stdout(), stdout: io.stdin })));

const hasNonEmptyChunk = (chunks: readonly (Uint8Array | string)[]) => chunks.some((chunk) => (Predicate.isString(chunk) ? chunk.length > 0 : chunk.byteLength > 0));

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
                        MutableRef.update(answered, (seen) => seen || hasNonEmptyChunk(chunks));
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
    const basePolicy =
        socketOptions.retryPolicy ??
        Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('5 seconds')]).pipe(
            Schedule.setInputType<Socket.SocketError>(),
            Schedule.while(({ input }) => !Schema.is(Socket.SocketOpenError)(input.reason)),
        );
    const retryPolicy = basePolicy.pipe(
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
