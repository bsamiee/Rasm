import { Array, Bytes, Cause, Context, Deferred, Duration, Effect, Exit, flow, Latch, Layer, Logger, Option, Predicate, Queue, Ref, Result, Schedule, Schema, type Scope, Stdio, Stream, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { type Rpc, RpcClient, type RpcGroup, RpcServer } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { Duplex } from '#/duplex';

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
type StdioServeOptions<Rpcs extends Rpc.Any> = NonNullable<Parameters<typeof RpcServer.make<Rpcs>>[1]> & NonNullable<Parameters<typeof RpcServer.layerProtocolStdio>[0]>;
type StdioLayerOptions<Rpcs extends Rpc.Any> = NonNullable<Parameters<typeof RpcServer.layer<Rpcs>>[1]> & NonNullable<Parameters<typeof RpcServer.layerProtocolStdio>[0]>;
type DuplexOptions<Local extends Rpc.Any, Remote extends Rpc.Any, Flatten extends boolean = false> = Parameters<typeof Duplex.dial<Local, Remote, Flatten>>[0] &
    SocketOptions & {
        readonly reconnect?: boolean | undefined;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();
const DECODER = new TextDecoder('utf-8', { fatal: false });
const DEFAULT_STDERR_TAIL_BYTES = 4096;
const DEFAULT_STDERR_DRAIN_TIMEOUT = Duration.millis(50);
const EMPTY_BYTES: Uint8Array = new Uint8Array();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? ENCODER.encode(chunk) : chunk);
const isNonEmptyChunk = (chunk: Uint8Array | string) => (Predicate.isString(chunk) ? chunk.length > 0 : chunk.byteLength > 0);
const openError = (cause: unknown) => Socket.SocketError.make({ reason: Socket.SocketOpenError.make({ kind: 'Unknown', cause }) });
const ensureOpenError = (error: Socket.SocketError) => (Schema.is(Socket.SocketOpenError)(error.reason) ? error : openError(error));
const closeError = (code: number, closeReason?: string) => Socket.SocketError.make({ reason: Socket.SocketCloseError.make({ code, closeReason }) });

const normalizeTailLimit = (raw: number | undefined): number => {
    const value = raw ?? DEFAULT_STDERR_TAIL_BYTES;
    if (value === Number.POSITIVE_INFINITY) {
        return Number.POSITIVE_INFINITY;
    }
    return Number.isFinite(value) && value > 0 ? Math.floor(value) : 0;
};

const sliceUtf8Tail = (bytes: Uint8Array, limit: number): Uint8Array => {
    let start = bytes.byteLength - limit;
    while (start < bytes.byteLength) {
        const byte = bytes[start];
        if (byte === undefined || (byte & 0xc0) !== 0x80) {
            break;
        }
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

const causeMessage = (cause: Cause.Cause<unknown>): string =>
    Result.match(Cause.findError(cause), {
        onSuccess: (error) => (Error.isError(error) ? error.message : Cause.pretty(cause)),
        onFailure: () => Cause.pretty(cause),
    });

const socket = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: SocketOptions) {
    const tailLimit = normalizeTailLimit(options?.stderrTailBytes);
    const drainTimeout = options?.stderrDrainTimeout === undefined ? DEFAULT_STDERR_DRAIN_TIMEOUT : Duration.fromInputUnsafe(options.stderrDrainTimeout);
    const onStderr = options?.onStderr;
    const [services, open, active] = yield* Effect.all([
        Effect.context<R>(),
        Latch.make(false),
        Ref.make<
            Option.Option<{
                readonly outgoing: Queue.Queue<Uint8Array, Cause.Done>;
                readonly close: (error: Socket.SocketError) => Effect.Effect<void>;
                readonly writeFailure: Effect.Effect<never, Socket.SocketError>;
            }>
        >(Option.none()),
    ]);
    const reader = Effect.gen(function* () {
        const { stdin, stdout, stderr, exitCode } = yield* Effect.mapError(spawn, openError);
        const [outgoing, closed, exited, stdinFailure, stderrTail] = yield* Effect.all([Queue.bounded<Uint8Array, Cause.Done>(0), Deferred.make<never, Socket.SocketError>(), Deferred.make<never, Socket.SocketError>(), Deferred.make<unknown>(), Ref.make<Uint8Array>(EMPTY_BYTES)]);
        const stderrDone = Latch.makeUnsafe(stderr === undefined);
        const close = (error: Socket.SocketError) => Deferred.fail(closed, error).pipe(Effect.andThen(Queue.end(outgoing)), Effect.asVoid);
        const writeFailure = Effect.gen(function* () {
            const [stdinCause, ended] = yield* Effect.all([Deferred.poll(stdinFailure), Deferred.poll(closed)]);
            if (Option.isSome(stdinCause)) {
                return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause: yield* stdinCause.value }) });
            }
            const cause = Option.isSome(ended) ? yield* Effect.flip(ended.value) : new Cause.NoSuchElementError('subprocess stdin closed');
            return yield* Socket.SocketError.make({ reason: Socket.SocketWriteError.make({ cause }) });
        });
        yield* Stream.fromQueue(outgoing).pipe(
            Stream.run(stdin),
            Effect.tapCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Deferred.succeed(stdinFailure, Cause.squash(cause)))),
            Effect.ignoreCause,
            Effect.ensuring(Queue.shutdown(outgoing)),
            Effect.forkScoped({ startImmediately: true }),
        );
        if (stderr !== undefined) {
            const consumeStderr = (chunk: Uint8Array) => {
                const record = tailLimit > 0 ? Ref.update(stderrTail, (held) => appendTail(held, chunk, tailLimit)) : Effect.void;
                const notify =
                    onStderr === undefined
                        ? Effect.void
                        : Effect.ignoreCause(
                              Effect.suspend(() => onStderr(chunk)),
                              { log: 'Unhandled', message: 'Subprocess onStderr failed' },
                          );
                return Effect.andThen(record, notify);
            };
            yield* stderr.pipe(Stream.runForEach(consumeStderr), Effect.ignoreCause, Effect.ensuring(stderrDone.open), Effect.forkScoped({ startImmediately: true }));
        }
        const readStderrTail = tailLimit > 0 ? Effect.timeoutOption(stderrDone.await, drainTimeout).pipe(Effect.andThen(Ref.get(stderrTail))) : Effect.succeed(EMPTY_BYTES);
        yield* exitCode === undefined
            ? Deferred.fail(exited, closeError(1000))
            : exitCode.pipe(
                  Effect.matchCauseEffect({
                      onSuccess: (code) => (code === 0 ? Deferred.fail(exited, closeError(1000)) : Effect.flatMap(readStderrTail, (tail) => Deferred.fail(exited, closeError(1006, formatFailureReason(`exit code ${code}`, tail))))),
                      onFailure: (cause) => (Cause.hasInterruptsOnly(cause) ? Effect.void : Effect.flatMap(readStderrTail, (tail) => Deferred.fail(exited, closeError(1006, formatFailureReason(causeMessage(cause), tail))))),
                  }),
                  Effect.forkScoped({ startImmediately: true }),
              );
        const read = yield* Stream.toPull(Stream.interruptWhen(stdout, closed.pipe(Deferred.await, Effect.ignore)));
        const entry = { outgoing, close, writeFailure };
        const clearActive = Ref.modify(active, (held) => (Option.isSome(held) && held.value === entry ? [true, Option.none()] : [false, held]));
        const closeIfOwned = (owned: boolean) => (owned ? open.close : Effect.void);
        yield* Effect.addFinalizer(() => clearActive.pipe(Effect.flatMap(closeIfOwned), Effect.andThen(close(closeError(1006)))));
        yield* Ref.set(active, Option.some(entry));
        yield* open.open;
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
                return yield* Effect.raceFirst(Deferred.await(exited), Deferred.await(closed));
            }
            return yield* Socket.SocketError.make({ reason: Socket.SocketReadError.make({ cause: failed.success }) });
        });
        return { pull, upgrade: Socket.SocketUpgradeError.unsupported };
    }).pipe(Effect.updateContext((context: Context.Context<Scope.Scope>) => Context.merge(services, context)));
    const current = open.whenOpen(Ref.get(active)).pipe(Effect.flatMap(Effect.fromOption), Effect.eventually);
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
    const writer = Effect.acquireRelease(Effect.succeed({ write, writeAll }), () => Ref.get(active).pipe(Effect.flatMap(flow(Option.map(flow(Struct.get('outgoing'), Queue.end)), Effect.transposeOption)), Effect.asVoid));
    return Socket.make({ reader, writer });
});

const stdio = Stdio.Stdio.use((io) => socket(Effect.succeed({ stdin: io.stdout(), stdout: io.stdin })));

const makeProtocol = Effect.fnUntraced(function* <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: ProtocolOptions) {
    const { onStderr, stderrTailBytes, stderrDrainTimeout, ...socketOptions } = options ?? {};
    const [channel, terminal] = yield* Effect.all([socket(spawn, { onStderr, stderrTailBytes, stderrDrainTimeout }), Deferred.make<never, Socket.SocketError>()]);
    yield* Effect.addFinalizer(() => Deferred.fail(terminal, closeError(1006)).pipe(Effect.asVoid));
    const reader = Effect.gen(function* () {
        const [{ pull, upgrade }, answered] = yield* Effect.all([channel.reader, Ref.make(false)]);
        const markAnswered = (chunks: readonly (Uint8Array | string)[]) => (chunks.some(isNonEmptyChunk) ? Ref.set(answered, true) : Effect.void);
        const onPullError = (error: Socket.SocketError) => Effect.flatMap(Ref.get(answered), (ok) => (ok ? error : ensureOpenError(error)));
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
    const retryPolicy = Schedule.fromStep(
        Effect.gen(function* () {
            const step = yield* Schedule.toStep(basePolicy);
            return Effect.fnUntraced(function* (now: number, input: Socket.SocketError) {
                const exit = yield* Effect.exit(step(now, input));
                if (Exit.isFailure(exit) && !Cause.hasInterruptsOnly(exit.cause)) {
                    yield* Deferred.fail(terminal, input);
                }
                return yield* exit;
            });
        }),
    );
    return yield* RpcClient.makeProtocolSocket({ ...socketOptions, pingInterval: socketOptions.pingInterval ?? Duration.infinity, retryPolicy }).pipe(Effect.provideService(Socket.Socket, Socket.make({ reader, writer })));
});

const serve = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options?: StdioServeOptions<Rpcs>) => {
    const { onStdinEnd, ...serverOptions } = options ?? {};
    return RpcServer.make(group, serverOptions).pipe(Effect.provide(RpcServer.layerProtocolStdio({ onStdinEnd })), Effect.provideService(Logger.LogToStderr, true));
};

const layerServer = <Rpcs extends Rpc.Any>(group: RpcGroup.RpcGroup<Rpcs>, options?: StdioLayerOptions<Rpcs>) => {
    const { onStdinEnd, ...serverOptions } = options ?? {};
    return RpcServer.layer(group, serverOptions).pipe(Layer.provide(RpcServer.layerProtocolStdio({ onStdinEnd })), Layer.provideMerge(Layer.succeed(Logger.LogToStderr)(true)));
};

const duplex = <E, R, Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options: DuplexOptions<Local, Remote, Flatten>) => {
    const { onStderr, stderrTailBytes, stderrDrainTimeout, reconnect = false, ...duplexOptions } = options;
    return Effect.flatMap(socket(spawn, { onStderr, stderrTailBytes, stderrDrainTimeout }), (channel) => (reconnect ? Duplex.dial(duplexOptions).pipe(Effect.provideService(Socket.Socket, channel)) : Duplex.connect(channel, duplexOptions)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Subprocess = {
    socket,
    stdio,
    makeProtocol,
    layerProtocol: <E, R>(spawn: Effect.Effect<Handle, E, R | Scope.Scope>, options?: ProtocolOptions) => Layer.effect(RpcClient.Protocol, makeProtocol(spawn, options)),
    serve,
    layerServer,
    duplex,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subprocess };
