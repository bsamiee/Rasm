import type { SshReader } from '@peculiar/ssh';
import { Signal } from '@rasm/process/signal';
import { Array, type Cause, Deferred, type Duration, Effect, Function, Number, Option, Queue, Ref, Result, Schema, Semaphore, Stream, String, SynchronizedRef, TxRef } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import type { Socket } from 'effect/socket';
import { SshError } from '#/errors';
import { Wire } from '#/wire';

// --- [VALUES] --------------------------------------------------------------------------

const MESSAGE = { open: 90, openConfirmation: 91, openFailure: 92, windowAdjust: 93, data: 94, extendedData: 95, eof: 96, close: 97, request: 98, success: 99, failure: 100 } as const;
const MAXIMUM_PACKET_SIZE = 32 * 1024;
const INITIAL_WINDOW_SIZE = 64 * MAXIMUM_PACKET_SIZE;
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Parameters<typeof Wire.pack>[0];

interface Link {
    readonly timeout: Duration.Input;
    readonly wire: Wire<Socket.SocketError>;
    readonly rest: Uint8Array;
    readonly writer: Socket.Writer;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSignal = Schema.decodeOption(Signal);
const encode = (type: number, ...body: Fields) => Wire.pack([[{ raw: Uint8Array.of(0, type) }, ...body]]);

const receive = <A, E>(wire: Link['wire'], frame: Uint8Array, handlers: Readonly<Record<number, (reader: SshReader) => Effect.Effect<A, E>>>) =>
    wire
        .read(frame, (reader): Effect.Effect<A, E | SshError> => {
            reader.readUint8();
            const type = reader.readUint8();
            reader.readUint32();
            return handlers[type]?.(reader) ?? SshError.of({ _tag: 'Protocol', detail: `unexpected message ${type}` }, wire.subject);
        })
        .pipe(Effect.flatten);

const openChannel = Effect.fnUntraced(function* ({ timeout, wire, rest, writer }: Link, kind: string, fields: Fields) {
    const toDisconnected = (detail: string) => SshError.from({ _tag: 'Disconnected', detail }, wire.subject);
    const unreachable = SshError.from({ _tag: 'Unreachable' }, wire.subject);
    const [openReply, tail] = yield* writer.write(encode(MESSAGE.open, kind, 0, INITIAL_WINDOW_SIZE, MAXIMUM_PACKET_SIZE, ...fields)).pipe(Effect.andThen(wire.next(rest)), Effect.timeout(timeout), Effect.catchTags({ SocketError: unreachable, TimeoutError: unreachable }));
    const peer = yield* receive(wire, openReply, {
        [MESSAGE.openConfirmation]: (reader) => Effect.succeed({ senderChannel: reader.readUint32(), windowSize: reader.readUint32(), maximumPacketSize: Math.max(1, reader.readUint32()) }),
        [MESSAGE.openFailure]: (reader) => SshError.of({ _tag: 'Refused', detail: `${reader.readUint32()} ${reader.readString()}`.trim() }, wire.subject),
    });

    // --- [SENDING]

    const openRef = SynchronizedRef.makeUnsafe(true);
    const put = (frames: Array.NonEmptyReadonlyArray<Uint8Array>) => Effect.mapError(writer.writeAll(frames), toDisconnected('connection lost'));
    const emit = (...frames: Array.NonEmptyReadonlyArray<Uint8Array>) => SynchronizedRef.updateEffect(openRef, (isOpen) => (isOpen ? Effect.as(put(frames), true) : toDisconnected('channel closed')()));
    const close = SynchronizedRef.updateEffect(openRef, (isOpen) => Effect.as(isOpen ? Effect.ignore(put([encode(MESSAGE.close, peer.senderChannel)])) : Effect.void, false));

    const initial: Result.Result<number, SshError> = Result.succeed(peer.windowSize);
    const credit = TxRef.makeUnsafe(initial);
    const transmit = (bytes: Uint8Array): Effect.Effect<void, SshError> =>
        bytes.length === 0
            ? Effect.void
            : Effect.uninterruptibleMask((restore) =>
                  Effect.gen(function* () {
                      const available = yield* credit.pipe(TxRef.get, Effect.flatMap(Effect.fromResult));
                      const size = Math.min(available, bytes.length, peer.maximumPacketSize);
                      yield* size === 0 ? Effect.txRetry : TxRef.set(credit, Result.succeed(available - size));
                      return size;
                  }).pipe(
                      Effect.tx,
                      restore,
                      Effect.tap((size) => emit(Wire.pack([10 + size, { raw: Uint8Array.of(0, MESSAGE.data) }, peer.senderChannel, size]), bytes.subarray(0, size))),
                  ),
              ).pipe(Effect.flatMap((size) => transmit(bytes.subarray(size))));

    // --- [RECEIVING]

    const [stdout, stderr, replies, consumedBytes] = yield* Effect.all([Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<Uint8Array, SshError | Cause.Done>(), Queue.unbounded<boolean, SshError>(), Ref.make(0)]);
    const status = Deferred.makeUnsafe<ChildProcessSpawner.ExitStatus, SshError>();
    const halt = (error: SshError) =>
        Effect.all(
            [
                TxRef.update(
                    credit,
                    Result.flatMap(() => Result.fail(error)),
                ),
                Queue.fail(stdout, error),
                Queue.fail(stderr, error),
                Queue.fail(replies, error),
                Deferred.fail(status, error),
            ],
            { discard: true },
        );
    const finish = Effect.andThen(Queue.end(stdout), Queue.end(stderr));
    const read = (output: Queue.Dequeue<Uint8Array, SshError | Cause.Done>) =>
        Stream.tap(Stream.fromQueue(output), ({ length }) =>
            Ref.modify(consumedBytes, (previousBytes) => (previousBytes + length < INITIAL_WINDOW_SIZE / 2 ? [0, previousBytes + length] : [previousBytes + length, 0])).pipe(
                Effect.flatMap((adjustment) => (adjustment > 0 ? Effect.ignore(emit(encode(MESSAGE.windowAdjust, peer.senderChannel, adjustment))) : Effect.void)),
            ),
        );
    const requestHandlers: Readonly<Record<string, (reader: SshReader) => Effect.Effect<unknown>>> = {
        'exit-status': (reader) => Deferred.succeed(status, { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(reader.readUint32()) }),
        'exit-signal': (reader) => {
            const name = reader.readString();
            return Option.match(decodeSignal(Array.headNonEmpty(String.split(name, '@'))), { onNone: () => Deferred.fail(status, SshError.of({ _tag: 'Protocol', detail: `unsupported exit signal ${name}` }, wire.subject)), onSome: (signal) => Deferred.succeed(status, { _tag: 'Signaled', signal }) });
        },
    };
    const handlers: Readonly<Record<number, (reader: SshReader) => Effect.Effect<unknown, SshError>>> = {
        [MESSAGE.windowAdjust]: (reader) => {
            const bytesToAdd = reader.readUint32();
            return TxRef.modify(credit, (windowResult) => [Result.match(windowResult, { onFailure: Function.constFalse, onSuccess: (bytes) => bytes + bytesToAdd > MAX_UINT32 }), Result.map(windowResult, Number.sum(bytesToAdd))]).pipe(
                Effect.flatMap((isOverflown) => (isOverflown ? SshError.of({ _tag: 'Protocol', detail: 'window overflow' }, wire.subject) : Effect.void)),
            );
        },
        [MESSAGE.data]: (reader) => Queue.offer(stdout, reader.readMpInt()),
        [MESSAGE.extendedData]: (reader) => {
            reader.readUint32();
            return Queue.offer(stderr, reader.readMpInt());
        },
        [MESSAGE.eof]: () => finish,
        [MESSAGE.close]: () => Effect.all([finish, close], { discard: true }),
        [MESSAGE.request]: (reader) => {
            const name = reader.readString();
            return reader.readUint8() === 0 ? (requestHandlers[name]?.(reader) ?? Effect.void) : Effect.ignore(emit(encode(MESSAGE.failure, peer.senderChannel)));
        },
        [MESSAGE.success]: () => Queue.offer(replies, true),
        [MESSAGE.failure]: () => Queue.offer(replies, false),
    };
    yield* Effect.addFinalizer(() => close);
    yield* Stream.unfold(tail, wire.next).pipe(
        Stream.takeUntil((frame) => frame[1] === MESSAGE.close),
        Stream.runForEach((frame) => receive(wire, frame, handlers)),
        Effect.catchTag('SocketError', (cause) => toDisconnected('connection lost')(cause)),
        Effect.catch(halt),
        Effect.ensuring(halt(toDisconnected('channel closed without exit status')())),
        Effect.forkScoped,
    );

    const inputLock = Semaphore.makeUnsafe(1);
    const endInput = TxRef.modify(credit, (current) => [Result.isSuccess(current), Result.flatMap(current, () => Result.fail(SshError.from({ _tag: 'Protocol', detail: 'write after eof' }, wire.subject)()))]).pipe(Effect.flatMap((writable) => (writable ? emit(encode(MESSAGE.eof, peer.senderChannel)) : Effect.void)));
    return {
        window: { size: INITIAL_WINDOW_SIZE, packet: MAXIMUM_PACKET_SIZE },
        status,
        stdout: read(stdout),
        stderr: read(stderr),
        close,
        send: (chunks: readonly Uint8Array[]) => Effect.forEach(chunks, transmit, { discard: true }).pipe(inputLock.withPermit),
        endInput,
        eof: inputLock.withPermit(endInput),
        request: (name: string, ...body: Fields) => emit(encode(MESSAGE.request, peer.senderChannel, name, false, ...body)),
        ask: (requests: readonly (readonly [name: string, ...body: Fields])[]) =>
            Array.match(requests, {
                onEmpty: () => Effect.succeed(Array.empty<boolean>()),
                onNonEmpty: (requestList) =>
                    emit(...Array.map(requestList, ([name, ...body]) => encode(MESSAGE.request, peer.senderChannel, name, true, ...body))).pipe(Effect.andThen(Queue.takeN(replies, requestList.length)), Effect.timeout(timeout), Effect.catchTag('TimeoutError', toDisconnected('timed out awaiting channel reply'))),
            }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openChannel };
