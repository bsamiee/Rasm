import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { ChildProcessTransport } from '@rasm/rpc/transport/child-process';
import { Array, type Cause, Deferred, type Duration, Effect, Exit, Fiber, Layer, Number, Path, PlatformError, Predicate, Queue, Ref, Schedule, Schema, Scope, Sink, Stdio, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Rpc, RpcClient, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';
import { Child } from '#/transport/child';

// --- [TYPES] ---------------------------------------------------------------------------

const Request = Schema.TaggedStruct('Request', { id: Schema.Int, tag: Schema.String });

// --- [FIXTURES] ------------------------------------------------------------------------

const Worker = RpcGroup.make(Rpc.make('run', { success: Schema.Int }), Rpc.make('crash'));

const connect = <Rpcs extends Rpc.Any, E, R>(group: RpcGroup.RpcGroup<Rpcs>, spawn: ChildProcessTransport<E, R>['spawn'], options?: Parameters<ChildProcessTransport<E, R>['makeProtocol']>[0]) =>
    RpcClient.make(group).pipe(Effect.provideServiceEffect(RpcClient.Protocol, new ChildProcessTransport({ spawn }).makeProtocol(options)), Effect.provide(RpcSerialization.layerNdjson));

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
        const client = yield* spawns.pipe(Ref.update(Number.increment), Effect.andThen(spawned), (spawn) => connect(Worker, spawn));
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
        const client = yield* spawns.pipe(Ref.updateAndGet(Number.increment), Effect.flatMap(worker), (spawn) => connect(Worker, spawn));
        assert.strictEqual(yield* client.run(), 1);
        yield* Effect.flip(client.crash());
        yield* TestClock.adjust('1 second');
        assert.strictEqual(yield* client.run(), 2);
    }),
);

it.effect(
    'starts its retry policy over after a child that outlasts its delay, and starts no more once children cut short spent it',
    Effect.fnUntraced(function* () {
        const spawns = yield* Ref.make(0);
        const client = yield* connect(Worker, Effect.flatMap(Ref.updateAndGet(spawns, Number.increment), worker), { retryPolicy: Schedule.max([Schedule.recurs(1), Schedule.spaced('1 second')]) });
        const crash = Effect.fnUntraced(function* (lasted: Duration.Input, waited: Duration.Input) {
            const generation = yield* client.run();
            yield* TestClock.adjust(lasted);
            yield* Effect.flip(client.crash());
            yield* TestClock.adjust(waited);
            return generation;
        });
        assert.deepStrictEqual(yield* Effect.all([crash(0, '1 second'), crash('1 hour', 0), crash(0, '1 second')]), [1, 2, 3]);
        yield* Effect.flip(client.run());
        assert.strictEqual(yield* Ref.get(spawns), 3);
    }),
);

it.effect(
    'fails a call whose request the child never reads once no further child starts',
    Effect.fnUntraced(function* () {
        const [reading, crash] = yield* Effect.all([Deferred.make<void>(), Deferred.make<ChildProcessSpawner.ExitCode>()]);
        const exitCode = Deferred.await(crash);
        const stalled = { stdin: Deferred.succeed(reading, undefined).pipe(Effect.andThen(Effect.never), Sink.fromEffect), stdout: Stream.make('{"_tag":"Pong"}\n').pipe(Stream.encodeText, Stream.concat(Stream.fromEffectDrain(exitCode))), exitCode };
        const client = yield* connect(Worker, Effect.succeed(stalled), { retryPolicy: Schedule.recurs(0) });
        const blocked = yield* client.run().pipe(Effect.flip, Effect.forkChild({ startImmediately: true }));
        yield* Deferred.await(reading);
        yield* Deferred.succeed(crash, ChildProcessSpawner.ExitCode(3));
        const expected = Socket.SocketCloseError.make({ code: 1006, closeReason: 'exit code 3' });
        assert.deepStrictEqual([(yield* Fiber.join(blocked)).reason, (yield* Effect.flip(client.run())).reason], [expected, expected]);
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
        const socket = yield* new ChildProcessTransport({ spawn: Effect.succeed({ stdin: Sink.drain, stdout: Stream.empty, stderr: Stream.fromIterable(stderr), exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(2)) }), stderrTail: limit, onStderr: (chunk) => Ref.update(seen, Array.append(chunk)) }).make();
        const { pull } = yield* socket.reader;
        assert.deepStrictEqual((yield* Effect.flip(pull)).reason, Socket.SocketCloseError.make({ code: 1006, closeReason }));
        assert.deepStrictEqual(yield* Ref.get(seen), stderr);
    }),
);

it.effect(
    'fails a write with the error that ended the stdin of the child',
    Effect.fnUntraced(function* () {
        const cause = PlatformError.systemError({ _tag: 'WriteZero', module: 'ChildProcessSpawner', method: 'stdin' });
        const socket = yield* new ChildProcessTransport({ spawn: Effect.succeed({ stdin: Sink.fail(cause), stdout: Stream.never, exitCode: Effect.never }) }).make();
        yield* socket.reader;
        const { write } = yield* socket.writer;
        assert.deepStrictEqual((yield* Effect.flip(write('request'))).reason, Socket.SocketWriteError.make({ cause }));
    }),
);

it.effect(
    'stdio reads stdin to its end, then closes normally',
    Effect.fnUntraced(function* () {
        const chunk = new TextEncoder().encode('request');
        const socket = yield* Effect.provide(Socket.Socket, ChildProcessTransport.layerStdio.pipe(Layer.provide(Stdio.layerTest({ stdin: Stream.make(chunk) }))));
        const { pull } = yield* socket.reader;
        assert.deepStrictEqual(yield* pull, [chunk]);
        assert.deepStrictEqual((yield* Effect.flip(pull)).reason, Socket.SocketCloseError.make({ code: 1000 }));
    }),
);

it.effect(
    'ends a read and a write the child never took normally once the scope of its reader ends',
    Effect.fnUntraced(function* () {
        const reading = yield* Scope.make();
        const socket = yield* new ChildProcessTransport({ spawn: Effect.succeed({ stdin: Sink.fromEffect(Effect.never), stdout: Stream.never, exitCode: Effect.never }) }).make();
        const { pull } = yield* Scope.provide(socket.reader, reading);
        const { write } = yield* socket.writer;
        const ended = yield* Effect.all([Effect.flip(pull), Effect.flip(write('request'))], { concurrency: 2 }).pipe(Effect.forkChild({ startImmediately: true }));
        yield* Scope.close(reading, Exit.void);
        const expected = Socket.SocketCloseError.make({ code: 1000 });
        assert.deepStrictEqual(
            (yield* Fiber.join(ended)).map(({ reason }) => reason),
            [expected, expected],
        );
    }),
);

it.live(
    'reads answers beside the log lines of a real process, starts another after its exit, and with none left fails calls with its exit code and last words',
    Effect.fnUntraced(function* () {
        const child = ChildProcess.make(process.execPath, [yield* Path.Path.use((path) => path.fromFileUrl(new URL('./child.ts', import.meta.url)))]);
        const started = yield* Queue.unbounded<void>();
        const restarting = yield* Effect.provideService(connect(Child, child), RpcClient.ConnectionHooks, { onConnect: Effect.asVoid(Queue.offer(started, undefined)), onDisconnect: Effect.void });
        const pid = Effect.andThen(Queue.take(started), restarting.pid());
        const first = yield* pid;
        yield* Effect.exit(restarting.crash());
        assert.notStrictEqual(yield* pid, first);
        const last = yield* connect(Child, child, { retryPolicy: Schedule.recurs(0) });
        yield* last.pid();
        const crashed = yield* Effect.flip(last.crash());
        assertTrue(crashed.reason._tag === 'SocketCloseError');
        assert.match(crashed.reason.closeReason ?? '', /^exit code 1: [\s\S]*pid asked[\s\S]*disk full$/v);
        assert.deepStrictEqual((yield* Effect.flip(last.pid())).reason, crashed.reason);
    }, Effect.provide(layer)),
);
