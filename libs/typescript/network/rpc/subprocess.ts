import { Array, Bytes, Cause, Context, Deferred, Duration, Effect, Exit, Fiber, Layer, Option, Predicate, Queue, Ref, Result, Schedule, Schema, type Scope, Stdio, Stream, TxRef } from 'effect';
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();
const DECODER = new TextDecoder('utf-8', { fatal: false });
const EMPTY_BYTES: Uint8Array = new Uint8Array();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? ENCODER.encode(chunk) : chunk);
const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const sliceUtf8Tail = (bytes: Uint8Array, limit: number): Uint8Array => {
    let start = bytes.byteLength - limit;
    while (start < bytes.byteLength && ((bytes[start] ?? 0) & 0xc0) === 0x80) {
        start += 1;
    }
    return bytes.slice(start);
};

const appendTail = (held: Uint8Array, chunk: Uint8Array, limit: number): Uint8Array => {
    if (limit <= 0 || chunk.byteLength === 0) {
        return held;
    }
    if (chunk.byteLength >= limit) {
        return sliceUtf8Tail(chunk, limit);
    }
    const combined = held.byteLength === 0 ? chunk : Bytes.concat([held, chunk]);
    return combined.byteLength > limit ? sliceUtf8Tail(combined, limit) : combined;
};

const formatFailureReason = (base: string, tail: Uint8Array): string => {
    const text = DECODER.decode(tail).trim();
    return text.length > 0 ? `${base}: ${text}` : base;
};

const socket = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: SocketOptions) {
    const rawLimit = options?.stderrTailBytes ?? 4096;
    const tailLimit = rawLimit === Number.POSITIVE_INFINITY || (Number.isFinite(rawLimit) && rawLimit > 0) ? Math.floor(rawLimit) : 0;
    const drainTimeout = options?.stderrDrainTimeout === undefined ? Duration.millis(50) : Duration.fromInputUnsafe(options.stderrDrainTimeout);
    const onStderr = options?.onStderr;
    const [services, active] = yield* Effect.all([
        Effect.context<R>(),
        TxRef.make<
            | {
                  readonly outgoing: Queue.Queue<Uint8Array, Cause.Done>;
                  readonly close: (error: Socket.SocketError) => Effect.Effect<void>;
                  readonly writeFailure: Effect.Effect<never, Socket.SocketError>;
              }
            | undefined
        >(undefined),
    ]);
    const reader = Effect.gen(function* () {
        const { stdin, stdout, stderr, exitCode } = yield* Effect.mapError(spawn, openError);
        const [outgoing, closed] = yield* Effect.all([Queue.bounded<Uint8Array, Cause.Done>(0), Deferred.make<never, Socket.SocketError>()]);
        const close = (error: Socket.SocketError) => Deferred.fail(closed, error).pipe(Effect.andThen(Queue.end(outgoing)), Effect.asVoid);
        let stdinError: Cause.Cause<unknown> | null = null;
        yield* Stream.fromQueue(outgoing).pipe(
            Stream.run(stdin),
            Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => {
                stdinError = cause;
                return Effect.void;
            }),
            Effect.ignoreCause,
            Effect.ensuring(Queue.shutdown(outgoing)),
            Effect.forkScoped({ startImmediately: true }),
        );
        const writeFailure = Effect.gen(function* () {
            if (stdinError !== null) {
                return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause: Cause.squash(stdinError) }) });
            }
            const ended = yield* Deferred.poll(closed);
            const cause = Option.isSome(ended) ? yield* Effect.flip(ended.value) : new Cause.NoSuchElementError('subprocess stdin closed');
            return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
        });
        let stderrTail: Uint8Array = EMPTY_BYTES;
        const consumeStderr = (chunk: Uint8Array): Effect.Effect<void> => {
            if (tailLimit > 0) {
                stderrTail = appendTail(stderrTail, chunk, tailLimit);
            }
            if (onStderr === undefined) {
                return Effect.void;
            }
            return Effect.suspend(() => onStderr(chunk)).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.ignoreCause(Effect.failCause(cause), { log: 'Unhandled', message: 'Subprocess onStderr failed' })));
        };
        const stderrFiber = stderr === undefined ? undefined : yield* stderr.pipe(Stream.runForEach(consumeStderr), Effect.ignoreCause, Effect.forkScoped({ startImmediately: true }));
        const readStderrTail: Effect.Effect<Uint8Array> = tailLimit > 0 && stderrFiber !== undefined ? Effect.timeoutOption(Fiber.await(stderrFiber), drainTimeout).pipe(Effect.andThen(Effect.sync(() => stderrTail))) : Effect.succeed(EMPTY_BYTES);
        const exitFiber =
            exitCode === undefined
                ? undefined
                : yield* exitCode.pipe(
                      Effect.matchCauseEffect({
                          onSuccess: (code) => (code === 0 ? Effect.succeed(closeError(1000)) : Effect.map(readStderrTail, (tail) => closeError(1006, formatFailureReason(`exit code ${code}`, tail)))),
                          onFailure: (cause) => {
                              if (Cause.hasInterruptsOnly(cause)) {
                                  return Effect.interrupt;
                              }
                              const error = cause.pipe(Cause.findError, Result.getOrUndefined);
                              const label = Error.isError(error) ? error.message : Cause.pretty(cause);
                              return Effect.map(readStderrTail, (tail) => closeError(1006, formatFailureReason(label, tail)));
                          },
                      }),
                      Effect.forkScoped({ startImmediately: true }),
                  );
        const read = yield* Stream.toPull(Stream.interruptWhen(stdout, closed.pipe(Deferred.await, Effect.ignore)));
        const entry = { outgoing, close, writeFailure };
        const clearActive = TxRef.update(active, (held) => (held === entry ? undefined : held));
        yield* Effect.addFinalizer(() => Effect.andThen(clearActive, close(closeError(1006))));
        yield* TxRef.set(active, entry);
        const pull = Effect.gen(function* () {
            const exit = yield* Effect.exit(read);
            if (Exit.isSuccess(exit)) {
                return exit.value;
            }
            const ended = yield* Deferred.poll(closed);
            if (Option.isSome(ended)) {
                return yield* ended.value;
            }
            const failed = Cause.findError(exit.cause);
            if (Result.isFailure(failed)) {
                return yield* Effect.failCause(failed.failure);
            }
            if (Cause.isDone(failed.success)) {
                const exitFailure = exitFiber === undefined ? closeError(1000) : Effect.flatMap(Fiber.join(exitFiber), Effect.fail);
                return yield* Effect.raceFirst(exitFailure, Deferred.await(closed));
            }
            return yield* Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: failed.success }) });
        });
        return { pull, upgrade: Socket.SocketUpgradeError.unsupported };
    }).pipe(Effect.updateContext((context: Context.Context<Scope.Scope>) => Context.merge(services, context)));
    const current = TxRef.get(active).pipe(
        Effect.filterOrElse(Predicate.isNotUndefined, () => Effect.txRetry),
        Effect.tx,
    );
    const write = Effect.fnUntraced(function* (chunk: Uint8Array | string | Socket.CloseEvent) {
        const held = yield* current;
        if (Socket.isCloseEvent(chunk)) {
            return yield* held.close(closeError(chunk.code, chunk.reason));
        }
        const accepted = yield* Queue.offer(held.outgoing, encodeChunk(chunk));
        return accepted ? undefined : yield* held.writeFailure;
    });
    const writeAll = Effect.fnUntraced(function* (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) {
        const held = yield* current;
        const remaining = yield* Queue.offerAll(held.outgoing, chunks.map(encodeChunk));
        return Array.isReadonlyArrayNonEmpty(remaining) ? yield* held.writeFailure : undefined;
    });
    const writer = Effect.acquireRelease(Effect.succeed({ write, writeAll }), () =>
        TxRef.get(active).pipe(
            Effect.flatMap((held) => (held === undefined ? Effect.void : Queue.end(held.outgoing))),
            Effect.asVoid,
        ),
    );
    return Socket.make({ reader, writer });
});

const stdio = Stdio.Stdio.use((io) => socket(Effect.succeed({ stdin: io.stdout(), stdout: io.stdin })));

const makeProtocol = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: ProtocolOptions) {
    const { onStderr, stderrTailBytes, stderrDrainTimeout, ...socketOptions } = options ?? {};
    const [channel, terminal] = yield* Effect.all([socket(spawn, { onStderr, stderrTailBytes, stderrDrainTimeout }), Deferred.make<never, Socket.SocketError>()]);
    yield* Effect.addFinalizer(() => Deferred.fail(terminal, closeError(1006)).pipe(Effect.asVoid));
    const reader = Effect.gen(function* () {
        const [{ pull, upgrade }, answered] = yield* Effect.all([channel.reader, Ref.make(false)]);
        const markAnswered = (chunks: readonly (Uint8Array | string)[]) => (chunks.some((chunk) => (Predicate.isString(chunk) ? chunk.length > 0 : chunk.byteLength > 0)) ? Ref.set(answered, true) : Effect.void);
        const onPullError = (error: Socket.SocketError) => Effect.flatMap(Ref.get(answered), (ok) => (ok || Schema.is(Socket.SocketOpenError)(error.reason) ? error : openError(error)));
        return {
            upgrade,
            pull: pull.pipe(Effect.tap(markAnswered), Effect.catch(onPullError)),
        };
    });
    const writer = Effect.map(channel.writer, ({ write, writeAll }) => ({
        write: (chunk: Uint8Array | string | Socket.CloseEvent) => Effect.raceFirst(Deferred.await(terminal), write(chunk)),
        writeAll: (chunks: Array.NonEmptyReadonlyArray<Uint8Array | string>) => Effect.raceFirst(Deferred.await(terminal), writeAll(chunks)),
    }));
    const basePolicy =
        socketOptions.retryPolicy ??
        Schedule.min([Schedule.exponential('100 millis', 1.5), Schedule.spaced('5 seconds')]).pipe(
            Schedule.setInputType<Socket.SocketError>(),
            Schedule.while(({ input }) => !Schema.is(Socket.SocketOpenError)(input.reason)),
        );
    const retryPolicy = basePolicy.pipe(
        Schedule.toStep,
        Effect.map((step) => (now: number, input: Socket.SocketError) => step(now, input).pipe(Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), () => Deferred.fail(terminal, input)))),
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
