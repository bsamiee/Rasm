import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { run } from '@rasm/process/run';
import { Array, Cause, Duration, Effect, Fiber, Ref, Sink, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = (text: string) => new TextEncoder().encode(text);

const makeHandle = (options: { readonly stdout?: Uint8Array; readonly stderr?: Uint8Array; readonly exitStatus: Effect.Effect<ChildProcessSpawner.ExitStatus> }) =>
    ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(42),
        exitCode: Effect.flatMap(options.exitStatus, (status) => (status._tag === 'Exited' ? Effect.succeed(status.code) : Effect.die('unexpected exitCode call on signaled handle'))),
        exitStatus: options.exitStatus,
        isRunning: Effect.succeed(false),
        kill: () => Effect.void,
        stdin: Sink.drain,
        stdout: options.stdout === undefined ? Stream.empty : Stream.make(options.stdout),
        stderr: options.stderr === undefined ? Stream.empty : Stream.make(options.stderr),
        all: Stream.empty,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(run, () => {
    it.effect(
        'returns command, stdout, and stderr without code on exit 0 for both text and raw bytes',
        Effect.fnUntraced(function* () {
            const binary = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0xff, 0x00]);
            const textSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: encode('hello'), stderr: encode('warn'), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }) })));
            const binarySpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: binary, stderr: encode('note'), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }) })));
            const textResult = yield* run(['echo', 'hello']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, textSpawner));
            const bytesResult = yield* run.bytes(['render', '-']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, binarySpawner));
            assert.deepStrictEqual(textResult, { command: 'echo hello', stdout: 'hello', stderr: 'warn' });
            assert.isFalse('code' in textResult);
            assert.strictEqual(bytesResult.command, 'render -');
            assert.deepStrictEqual(bytesResult.stdout, binary);
            assert.strictEqual(bytesResult.stderr, 'note');
            assert.isFalse('code' in bytesResult);
        }),
    );

    it.effect(
        'fails with ExitError preserving stdout and stderr on non-zero exit and on signal',
        Effect.fnUntraced(function* () {
            const exitedSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: encode('partial'), stderr: encode('boom'), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(3) }) })));
            const signaledSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: encode('before kill'), stderr: encode('killed'), exitStatus: Effect.succeed({ _tag: 'Signaled', signal: 'SIGTERM' }) })));
            const exited = yield* Effect.flip(run(['tool', '--fail']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, exitedSpawner)));
            const signaled = yield* Effect.flip(run.bytes(['worker']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, signaledSpawner)));
            assert.strictEqual(exited._tag, 'ExitError');
            if (exited._tag === 'ExitError') {
                assert.deepStrictEqual(exited.reason, { _tag: 'Exited', code: 3 });
                assert.strictEqual(exited.stdout, 'partial');
                assert.strictEqual(exited.stderr, 'boom');
            }
            assert.strictEqual(signaled._tag, 'ExitError');
            if (signaled._tag === 'ExitError') {
                assert.deepStrictEqual(signaled.reason, { _tag: 'Signaled', signal: 'SIGTERM' });
                assert.strictEqual(signaled.stdout, 'before kill');
                assert.strictEqual(signaled.stderr, 'killed');
            }
        }),
    );

    it.effect(
        'sets root stdin default without clobbering piped stages and sets bounded kill options',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = ChildProcessSpawner.make((command) =>
                Effect.as(Ref.update(captured, Array.append(command)), makeHandle({ exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }) })),
            );
            const pipeline = ChildProcess.make('producer').pipe(ChildProcess.pipeTo(ChildProcess.make('consumer')));
            const unbounded = yield* run(pipeline).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            const bounded = yield* run(['work'], { within: Duration.seconds(2) }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            assert.strictEqual(unbounded.command, 'producer | consumer');
            assert.strictEqual(bounded.command, 'work');
            const [first, second] = yield* Ref.get(captured);
            assert.isDefined(first);
            assert.isDefined(second);
            if (ChildProcess.isPipedCommand(first) && ChildProcess.isStandardCommand(first.left) && ChildProcess.isStandardCommand(first.right)) {
                assert.strictEqual(first.left.options.stdin, 'ignore');
                assert.isUndefined(first.right.options.stdin);
                assert.strictEqual(first.left.options.detached, false);
                assert.strictEqual(first.right.options.detached, false);
            }
            if (ChildProcess.isStandardCommand(second)) {
                assert.isUndefined(second.options.detached);
                assert.deepStrictEqual(second.options.forceKillAfter, Duration.millis(100));
            }
        }),
    );

    it.effect(
        'fails with TimeoutError when within deadline elapses',
        Effect.fnUntraced(function* () {
            const hangingSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ exitStatus: Effect.never })));
            const fiber = yield* run(['hang'], { within: Duration.millis(50) }).pipe(
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, hangingSpawner),
                Effect.flip,
                Effect.forkChild,
            );
            yield* TestClock.adjust(Duration.millis(50));
            const error = yield* Fiber.join(fiber);
            assert.isTrue(Cause.isTimeoutError(error));
            assert.include(error.message, 'hang');
            assert.include(error.message, '50ms');
        }),
    );

    it.layer(nodeServices, { excludeTestServices: true })('live OS processes', (suite) => {
        suite.effect(
            'captures stdout on exit 0, non-zero exit, self-signal, and ChildProcess.pipeTo pipeline',
            Effect.fnUntraced(function* () {
                const ok = yield* run([process.execPath, '-e', 'process.stdout.write("ok")']);
                const signaled = yield* Effect.flip(run([process.execPath, '-e', 'process.stdout.write("flushed"); process.kill(process.pid, "SIGTERM")']));
                const piped = yield* run(ChildProcess.make(process.execPath, ['-e', 'process.stdout.write("abc")']).pipe(ChildProcess.pipeTo(ChildProcess.make(process.execPath, ['-e', 'let d=""; process.stdin.on("data", c => d += c); process.stdin.on("end", () => process.stdout.write(d.toUpperCase()))']))));
                assert.strictEqual(ok.stdout, 'ok');
                assert.strictEqual(signaled._tag, 'ExitError');
                if (signaled._tag === 'ExitError') {
                    assert.deepStrictEqual(signaled.reason, { _tag: 'Signaled', signal: 'SIGTERM' });
                    assert.strictEqual(signaled.stdout, 'flushed');
                }
                assert.strictEqual(piped.stdout, 'ABC');
            }),
        );
    });
});
