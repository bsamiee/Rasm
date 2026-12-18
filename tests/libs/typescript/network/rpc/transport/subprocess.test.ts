import { assert, describe, it } from '@effect/vitest';
import { Subprocess } from '@rasm/rpc/transport/subprocess';
import { Array, Cause, Deferred, Duration, Effect, Layer, Number, PlatformError, Predicate, Queue, Ref, Schema, Sink, Stdio, Stream } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { Rpc, RpcClient, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const Asked = RpcGroup.make(Rpc.make('instance', { success: Schema.String }));
const RequestFrame = Schema.TaggedStruct('Request', { id: Schema.Union([Schema.String, Schema.Finite]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeResponder = Effect.gen(function* () {
    const [spawns, killFirst, restarted] = yield* Effect.all([Ref.make(0), Deferred.make<void>(), Deferred.make<void>()]);
    const spawn = Effect.gen(function* () {
        const count = yield* Ref.updateAndGet(spawns, Number.increment);
        const [requests, exit] = yield* Effect.all([Queue.unbounded<unknown, Cause.Done>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
        yield* [Deferred.await(killFirst).pipe(Effect.andThen(Deferred.succeed(exit, ChildProcessSpawner.ExitCode(1))), Effect.andThen(Queue.end(requests)), Effect.forkScoped), Deferred.succeed(restarted, undefined)].at(count - 1) ?? Effect.void;
        const parser = RpcSerialization.ndjson.makeUnsafe();
        return {
            stdin: Sink.forEach((bytes: Uint8Array) => Queue.offerAll(requests, parser.decode(bytes))),
            stdout: Stream.fromQueue(requests).pipe(
                Stream.filterMap(Schema.decodeUnknownResult(RequestFrame)),
                Stream.map(({ id }) => parser.encode({ _tag: 'Exit', requestId: id, exit: { _tag: 'Success', value: `spawn-${count}` } })),
                Stream.filter(Predicate.isString),
                Stream.encodeText,
            ),
            exitCode: Deferred.await(exit),
        };
    });
    return { spawns: Ref.get(spawns), spawn, crashFirst: Deferred.succeed(killFirst, undefined), restarted: Deferred.await(restarted) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Subprocess.layerProtocol, () => {
    it.effect(
        'stops with SocketOpenError and does not respawn when the child exits before answering',
        Effect.fnUntraced(function* () {
            const spawns = yield* Ref.make(0);
            const spawn = Ref.update(spawns, Number.increment).pipe(Effect.as({ stdin: Sink.drain, stdout: Stream.empty, exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(1)) }));
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            const failed = yield* Effect.flip(client.instance());
            assert.deepStrictEqual([Schema.is(Socket.SocketOpenError)(failed.reason), yield* Ref.get(spawns)], [true, 1]);
        }, Effect.scoped),
    );

    it.effect(
        'respawns after a post-answer crash and serves the next call',
        Effect.fnUntraced(function* () {
            const { spawn, spawns, crashFirst, restarted } = yield* makeResponder;
            const protocol = yield* Layer.build(Subprocess.layerProtocol(spawn).pipe(Layer.provide(RpcSerialization.layerNdjson)));
            const client = yield* RpcClient.make(Asked).pipe(Effect.provide(protocol));
            const first = yield* client.instance();
            yield* crashFirst;
            yield* TestClock.adjust('100 millis');
            yield* restarted;
            const second = yield* client.instance();
            assert.deepStrictEqual([first, second, yield* spawns], ['spawn-1', 'spawn-2', 2]);
        }, Effect.scoped),
    );
});

describe(Subprocess.socket, () => {
    it.effect.each([
        { limit: 0, reason: 'exit code 2' },
        { limit: 6, reason: 'exit code 2: tail' },
        { limit: 64, reason: 'exit code 2: prefix🌞tail' },
    ])(
        'drains all stderr but reports only $limit tail bytes, discarding a truncated codepoint',
        Effect.fnUntraced(function* ({ limit, reason }) {
            const stderr = ['prefix', '🌞tail'].map((text) => new TextEncoder().encode(text));
            const seen = yield* Ref.make<readonly Uint8Array[]>([]);
            const sock = yield* Subprocess.socket(Effect.succeed({ stdin: Sink.drain, stdout: Stream.empty, stderr: Stream.fromIterable(stderr), exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(2)) }), { stderrTailBytes: limit, onStderr: (chunk) => Ref.update(seen, Array.append(chunk)) });
            const reader = yield* sock.reader;
            const failed = yield* Effect.flip(reader.pull);
            assert.deepStrictEqual(failed.reason, Socket.SocketCloseError.make({ code: 1006, closeReason: reason }));
            assert.deepStrictEqual(yield* Ref.get(seen), stderr);
        }),
    );

    it.effect(
        'reports the underlying broken pipe when the child stops accepting input',
        Effect.fnUntraced(function* () {
            const failure = PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin', syscall: 'write', description: 'fixture pipe closed' });
            const socket = yield* Subprocess.socket(Effect.succeed({ stdin: Sink.fail(failure), stdout: Stream.never, exitCode: Effect.never }));
            yield* socket.reader;
            const writer = yield* socket.writer;
            yield* TestClock.adjust(Duration.zero);
            const refused = yield* Effect.flip(writer.write('request'));
            assert.deepStrictEqual(refused.reason, Socket.SocketWriteError.make({ cause: failure }));
        }),
    );

    it.effect(
        'closes stdio normally at stdin EOF',
        Effect.fnUntraced(function* () {
            const stdioSocket = yield* Subprocess.stdio.pipe(Effect.provide(Stdio.layerTest({ stdin: Stream.empty })));
            const reader = yield* stdioSocket.reader;
            const failed = yield* Effect.flip(reader.pull);
            assert.deepStrictEqual(failed.reason, Socket.SocketCloseError.make({ code: 1000 }));
        }),
    );
});
