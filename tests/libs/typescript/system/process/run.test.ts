import * as NodeServices from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertTrue } from '@effect/vitest/utils';
import { run } from '@rasm/process/run';
import { Array, Cause, Duration, Effect, Fiber, Option, Predicate, Redacted, Ref, Sink, Stream, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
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
        'returns displayed command, stdout, and stderr without code on exit 0 for both text and raw bytes',
        Effect.fnUntraced(function* () {
            const binary = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0xff, 0x00]);
            const textSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: encode('hello'), stderr: encode('warn'), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }) })));
            const binarySpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: binary, stderr: encode('note'), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }) })));
            const textResult = yield* run(['curl', '-H', Redacted.make('secret-token'), 'two words']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, textSpawner));
            const bytesResult = yield* run.bytes(['render', '-']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, binarySpawner));
            assert.deepStrictEqual(textResult, { command: "curl -H <redacted> 'two words'", stdout: 'hello', stderr: 'warn' });
            assert.isFalse('code' in textResult);
            assert.strictEqual(bytesResult.command, 'render -');
            assert.deepStrictEqual(bytesResult.stdout, binary);
            assert.strictEqual(bytesResult.stderr, 'note');
            assert.isFalse('code' in bytesResult);
        }),
    );

    it.effect(
        'fails with ExitError redacting secret words and preserving stdout and stderr on non-zero exit and signal',
        Effect.fnUntraced(function* () {
            const exitedSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: encode('partial'), stderr: encode('boom'), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(3) }) })));
            const signaledSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ stdout: encode('before kill'), stderr: encode('killed'), exitStatus: Effect.succeed({ _tag: 'Signaled', signal: 'SIGTERM' }) })));
            const exited = yield* Effect.flip(run(['tool', '--token', Redacted.make('top-secret')]).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, exitedSpawner)));
            const signaled = yield* Effect.flip(run.bytes(['worker']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, signaledSpawner)));
            assertTrue(exited._tag === 'ExitError');
            assert.deepStrictEqual({ command: exited.command, reason: exited.reason, stdout: exited.stdout, stderr: exited.stderr }, { command: 'tool --token <redacted>', reason: { _tag: 'Exited', code: 3 }, stdout: 'partial', stderr: 'boom' });
            assert.notInclude(exited.message, 'top-secret');
            assertTrue(signaled._tag === 'ExitError');
            assert.deepStrictEqual({ command: signaled.command, reason: signaled.reason, stdout: signaled.stdout, stderr: signaled.stderr }, { command: 'worker', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: 'before kill', stderr: 'killed' });
        }),
    );

    it.effect(
        'applies defaults without clobbering piped stages or explicit caller options and propagates trace context',
        Effect.fnUntraced(function* () {
            const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
            const spawner = ChildProcessSpawner.make((command) => captured.pipe(Ref.update(Array.append(command)), Effect.as(makeHandle({ exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }) }))));
            const span = Tracer.externalSpan({ traceId: '0123456789abcdef0123456789abcdef', spanId: '0123456789abcdef', sampled: true });
            const pipeline = ChildProcess.make('producer').pipe(ChildProcess.pipeTo(ChildProcess.make('consumer'), { from: 'stderr' }));
            const fdPipe = ChildProcess.make('producer').pipe(ChildProcess.pipeTo(ChildProcess.make('consumer'), { to: 'fd3' }));
            const unbounded = yield* run(pipeline).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            const bounded = yield* run(['work'], { within: Duration.seconds(2) }).pipe(Effect.provideService(Tracer.ParentSpan, span), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* run(['custom-unbounded'], { stdin: 'pipe', detached: true, extendEnv: false }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* run(['custom-bounded'], { within: Duration.seconds(2), forceKillAfter: Duration.seconds(5) }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            yield* run(fdPipe).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            assert.strictEqual(unbounded.command, 'producer | consumer');
            assert.strictEqual(bounded.command, 'work');

            const [first, second, third, fourth, fifth] = yield* Ref.get(captured);
            assertDefined(first);
            assertDefined(second);
            assertDefined(third);
            assertDefined(fourth);
            assertDefined(fifth);

            assertTrue(ChildProcess.isPipedCommand(first));
            assert.strictEqual(first.options.from, 'stderr');
            assertTrue(ChildProcess.isStandardCommand(first.left));
            assertTrue(ChildProcess.isStandardCommand(first.right));
            assert.strictEqual(first.left.options.stdin, 'ignore');
            assert.strictEqual(first.right.options.stdin, 'ignore');
            assert.strictEqual(first.left.options.detached, false);
            assert.strictEqual(first.right.options.detached, false);
            assert.isUndefined(first.left.options.forceKillAfter);
            assert.isUndefined(first.right.options.forceKillAfter);

            assertTrue(ChildProcess.isStandardCommand(second));
            assert.strictEqual(second.options.stdin, 'ignore');
            assert.isUndefined(second.options.detached);
            assert.deepStrictEqual(second.options.forceKillAfter, Duration.millis(100));
            const traceparent = second.options.env?.['TRACEPARENT'];
            assertTrue(Predicate.isString(traceparent));
            const propagated = HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent }));
            assertTrue(Option.isSome(propagated));
            assert.strictEqual(propagated.value.traceId, span.traceId);
            assert.notStrictEqual(propagated.value.spanId, span.spanId);
            assert.strictEqual(propagated.value.sampled, true);

            assertTrue(ChildProcess.isStandardCommand(third));
            assert.strictEqual(third.options.stdin, 'pipe');
            assert.strictEqual(third.options.detached, true);
            assert.strictEqual(third.options.extendEnv, false);

            assertTrue(ChildProcess.isStandardCommand(fourth));
            assert.deepStrictEqual(fourth.options.forceKillAfter, Duration.seconds(5));

            assertTrue(ChildProcess.isPipedCommand(fifth));
            assertTrue(ChildProcess.isStandardCommand(fifth.left));
            assertTrue(ChildProcess.isStandardCommand(fifth.right));
            assert.strictEqual(fifth.left.options.stdin, 'ignore');
            assert.strictEqual(fifth.right.options.stdin, 'ignore');
        }),
    );

    it.effect(
        'fails with TimeoutError when within deadline elapses or is negative infinity',
        Effect.fnUntraced(function* () {
            const hangingSpawner = ChildProcessSpawner.make(() => Effect.succeed(makeHandle({ exitStatus: Effect.never })));
            const fiber = yield* run(['hang', Redacted.make('secret')], { within: Duration.millis(50) }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, hangingSpawner), Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(50));
            const error = yield* Fiber.join(fiber);
            assert.isTrue(Cause.isTimeoutError(error));
            assert.include(error.message, 'hang <redacted>');
            assert.include(error.message, '50ms');
            assert.notInclude(error.message, 'secret');

            const expiredFiber = yield* run(['expired'], { within: Duration.negativeInfinity }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, hangingSpawner), Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.zero);
            const expiredExit = expiredFiber.pollUnsafe();
            assertDefined(expiredExit);
            assertTrue(expiredExit._tag === 'Success');
            assert.isTrue(Cause.isTimeoutError(expiredExit.value));
        }),
    );

    it.layer(NodeServices.layer, { excludeTestServices: true })('live OS processes', (suite) => {
        suite.effect(
            'captures stdout on exit 0, non-zero exit, self-signal, and ChildProcess.pipeTo pipeline',
            Effect.fnUntraced(function* () {
                const ok = yield* run([process.execPath, '-e', 'process.stdout.write("ok")']);
                const exited = yield* Effect.flip(run([process.execPath, '-e', 'process.stdout.write("out"); process.stderr.write("err"); process.exit(7)']));
                const signaled = yield* Effect.flip(run([process.execPath, '-e', 'process.stdout.write("flushed"); process.kill(process.pid, "SIGTERM")']));
                const piped = yield* run(ChildProcess.make(process.execPath, ['-e', 'process.stdout.write("abc")']).pipe(ChildProcess.pipeTo(ChildProcess.make(process.execPath, ['-e', 'let d=""; process.stdin.on("data", c => d += c); process.stdin.on("end", () => process.stdout.write(d.toUpperCase()))']))));
                assert.strictEqual(ok.stdout, 'ok');
                assertTrue(exited._tag === 'ExitError');
                assert.deepStrictEqual({ reason: exited.reason, stdout: exited.stdout, stderr: exited.stderr }, { reason: { _tag: 'Exited', code: 7 }, stdout: 'out', stderr: 'err' });
                assertTrue(signaled._tag === 'ExitError');
                assert.deepStrictEqual({ reason: signaled.reason, stdout: signaled.stdout }, { reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: 'flushed' });
                assert.strictEqual(piped.stdout, 'ABC');
            }),
        );
    });
});
