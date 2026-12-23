import { assert, it } from '@effect/vitest';
import { Subprocess } from '@rasm/rpc/transport/subprocess';
import { Array, type Cause, Deferred, Effect, Layer, Number, PlatformError, Predicate, Queue, Ref, Schema, Sink, Stdio, Stream } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { Rpc, RpcClient, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Request = Schema.TaggedStruct('Request', { id: Schema.Int, tag: Schema.String });

// --- [FIXTURES] ------------------------------------------------------------------------

const Worker = RpcGroup.make(Rpc.make('run', { success: Schema.Int }), Rpc.make('crash'));

const connect = <E>(spawn: Parameters<typeof Subprocess.layerProtocol<E, never>>[0]) =>
    Subprocess.layerProtocol(spawn).pipe(
        Layer.provide(RpcSerialization.layerNdjson),
        Layer.build,
        Effect.flatMap((protocol) => Worker.pipe(RpcClient.make, Effect.provide(protocol))),
    );

const worker = Effect.fnUntraced(function* (generation: number) {
    const requests = yield* Queue.unbounded<unknown, Cause.Done>();
    const exited = yield* Deferred.make<ChildProcessSpawner.ExitCode>();
    const frames = RpcSerialization.ndjson.makeUnsafe();
    return {
        stdin: Sink.forEach((bytes: Uint8Array) => Queue.offerAll(requests, frames.decode(bytes))),
        stdout: Stream.fromQueue(requests).pipe(
            Stream.filterMap(Schema.decodeUnknownResult(Request)),
            Stream.takeWhile(({ tag }) => tag !== 'crash'),
            Stream.map(({ id }) => frames.encode({ _tag: 'Exit', requestId: id, exit: { _tag: 'Success', value: generation } })),
            Stream.filter(Predicate.isString),
            Stream.encodeText,
            Stream.ensuring(Deferred.succeed(exited, ChildProcessSpawner.ExitCode(1))),
        ),
        exitCode: Deferred.await(exited),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { child: 'cannot start', spawned: Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcessSpawner', method: 'spawn' })) },
    { child: 'exits before its first answer', spawned: Effect.succeed({ stdin: Sink.drain, stdout: Stream.empty, exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(1)) }) },
])(
    'fails calls without starting another child when the child $child',
    Effect.fnUntraced(function* ({ spawned }) {
        const spawns = yield* Ref.make(0);
        const client = yield* spawns.pipe(Ref.update(Number.increment), Effect.andThen(spawned), connect);
        const failed = yield* Effect.flip(client.run());
        yield* TestClock.adjust('1 minute');
        assert.strictEqual(failed.reason._tag, 'SocketOpenError');
        assert.strictEqual(yield* Ref.get(spawns), 1);
    }),
);

it.effect(
    'starts another child after one that answered crashes',
    Effect.fnUntraced(function* () {
        const spawns = yield* Ref.make(0);
        const client = yield* spawns.pipe(Ref.updateAndGet(Number.increment), Effect.flatMap(worker), connect);
        assert.strictEqual(yield* client.run(), 1);
        yield* Effect.flip(client.crash());
        yield* TestClock.adjust('1 second');
        assert.strictEqual(yield* client.run(), 2);
    }),
);

it.effect.each([
    { limit: 0, closeReason: 'exit code 2' },
    { limit: 6, closeReason: 'exit code 2: tail' },
    { limit: 64, closeReason: 'exit code 2: prefix🌞tail' },
])(
    'closes with the last $limit bytes of stderr, without a cut character, after passing on all of it',
    Effect.fnUntraced(function* ({ limit, closeReason }) {
        const stderr = ['prefix', '🌞tail'].map((text) => new TextEncoder().encode(text));
        const seen = yield* Ref.make<readonly Uint8Array[]>([]);
        const socket = yield* Subprocess.socket(Effect.succeed({ stdin: Sink.drain, stdout: Stream.empty, stderr: Stream.fromIterable(stderr), exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(2)) }), { stderrTailBytes: limit, onStderr: (chunk) => Ref.update(seen, Array.append(chunk)) });
        const { pull } = yield* socket.reader;
        assert.deepStrictEqual((yield* Effect.flip(pull)).reason, Socket.SocketCloseError.make({ code: 1006, closeReason }));
        assert.deepStrictEqual(yield* Ref.get(seen), stderr);
    }),
);

it.effect(
    'fails a write with the error that ended the stdin of the child',
    Effect.fnUntraced(function* () {
        const cause = PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin' });
        const socket = yield* Subprocess.socket(Effect.succeed({ stdin: Sink.fail(cause), stdout: Stream.never, exitCode: Effect.never }));
        yield* socket.reader;
        const { write } = yield* socket.writer;
        assert.deepStrictEqual((yield* Effect.flip(write('request'))).reason, Socket.SocketWriteError.make({ cause }));
    }),
);

it.effect(
    'stdio reads stdin to its end, then closes normally',
    Effect.fnUntraced(function* () {
        const chunk = new TextEncoder().encode('request');
        const socket = yield* Effect.provide(Subprocess.stdio, Stdio.layerTest({ stdin: Stream.make(chunk) }));
        const { pull } = yield* socket.reader;
        assert.deepStrictEqual(yield* pull, [chunk]);
        assert.deepStrictEqual((yield* Effect.flip(pull)).reason, Socket.SocketCloseError.make({ code: 1000 }));
    }),
);
