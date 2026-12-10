import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertSome, assertTrue } from '@effect/vitest/utils';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Duration, Effect, Option, Predicate, Record, Redacted, Ref, Sink, Stream, Tracer } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OK = { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) } as const;
const EXTERNAL = Tracer.externalSpan({ traceId: '0123456789abcdef0123456789abcdef', spanId: '0123456789abcdef', sampled: true });
const LIVE_OPTIONS = { extendEnv: false, env: {}, detached: false };

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = (text: string) => new TextEncoder().encode(text);

const makeHandle = (options: { readonly stdout?: readonly Uint8Array[]; readonly stderr?: readonly Uint8Array[]; readonly exitStatus?: Effect.Effect<ChildProcessSpawner.ExitStatus> } = {}) => {
    const status = options.exitStatus ?? Effect.succeed(OK);
    return ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(42),
        exitCode: Effect.flatMap(status, (exited) => (exited._tag === 'Exited' ? Effect.succeed(exited.code) : Effect.die('unexpected exitCode call on signaled handle'))),
        exitStatus: status,
        isRunning: Effect.succeed(false),
        kill: () => Effect.void,
        stdin: Sink.drain,
        stdout: Stream.fromIterable(options.stdout ?? []),
        stderr: Stream.fromIterable(options.stderr ?? []),
        all: Stream.empty,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });
};

const returning = (options: Parameters<typeof makeHandle>[0] = {}) =>
    Effect.provideService(
        ChildProcessSpawner.ChildProcessSpawner,
        ChildProcessSpawner.make(() => Effect.succeed(makeHandle(options))),
    );

const observeRun = Effect.fnUntraced(function* (target: Parameters<typeof run>[0], options?: Parameters<typeof run>[1]) {
    const captured = yield* Ref.make<readonly ChildProcess.Command[]>([]);
    const result = yield* run(target, options).pipe(
        Effect.provideService(
            ChildProcessSpawner.ChildProcessSpawner,
            ChildProcessSpawner.make((command) => captured.pipe(Ref.update(Array.append(command)), Effect.as(makeHandle()))),
        ),
    );
    const commands = yield* Ref.get(captured);
    assert.lengthOf(commands, 1);
    const [command] = commands;
    assertDefined(command);
    return { command, result };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(run, () => {
    it.effect(
        'returns the redacted displayed command and all output on a successful exit',
        Effect.fnUntraced(function* () {
            const result = yield* run(['tool', '-H', Redacted.make('synthetic-token'), 'two words']).pipe(returning({ stdout: [encode('hello')], stderr: [encode('warn')] }));
            assert.deepStrictEqual(result, { subject: "tool -H <redacted> 'two words'", stdout: 'hello', bytes: encode('hello'), stderr: 'warn' });
        }),
    );

    it.effect(
        'retains exact stdout bytes even when they are not valid UTF-8',
        Effect.fnUntraced(function* () {
            const binary = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0xff, 0x00]);
            const result = yield* run(['render', '-']).pipe(returning({ stdout: [binary], stderr: [encode('note')] }));
            assert.deepStrictEqual(result, { subject: 'render -', bytes: binary, stdout: '�PNG�\0', stderr: 'note' });
        }),
    );

    it.effect(
        'decodes both streams across split UTF-8 code points',
        Effect.fnUntraced(function* () {
            const stdout = [new Uint8Array([0x41, 0xf0]), new Uint8Array([0x9f, 0x8c]), new Uint8Array([0x8d, 0x5a])];
            const stderr = [new Uint8Array([0xe2]), new Uint8Array([0x82]), new Uint8Array([0xac, 0x21])];
            const result = yield* run(['encode']).pipe(returning({ stdout, stderr }));
            assert.deepStrictEqual(result, { subject: 'encode', stdout: 'A🌍Z', bytes: new Uint8Array([0x41, 0xf0, 0x9f, 0x8c, 0x8d, 0x5a]), stderr: '€!' });
        }),
    );

    it.effect.each([
        { status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(3) } as const, message: 'tool --token <redacted> exited 3: diagnostic' },
        { status: { _tag: 'Signaled', signal: 'SIGTERM' } as const, message: 'tool --token <redacted> signaled SIGTERM: diagnostic' },
    ])(
        'reports partial streams and redacted subject on $status._tag',
        Effect.fnUntraced(function* ({ status, message }) {
            const error = yield* Effect.flip(run(['tool', '--token', Redacted.make('synthetic-token')]).pipe(returning({ stdout: [encode('partial')], stderr: [encode('diagnostic')], exitStatus: Effect.succeed(status) })));
            assertTrue(error._tag === 'ExitError');
            assert.deepStrictEqual({ subject: error.subject, reason: error.reason, stdout: error.stdout, stderr: error.stderr, message: error.message }, { subject: 'tool --token <redacted>', reason: status, stdout: 'partial', stderr: 'diagnostic', message });
        }),
    );

    it.effect.each([
        { name: 'successful exit', status: OK, expected: { 'process.command_line': 'tool --key <redacted>', 'process.exit.code': 0 } },
        { name: 'nonzero exit', status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(9) } as const, expected: { 'process.command_line': 'tool --key <redacted>', 'process.exit.code': 9 } },
        { name: 'signal', status: { _tag: 'Signaled', signal: 'SIGTERM' } as const, expected: { 'process.command_line': 'tool --key <redacted>', 'error.type': 'SIGTERM' } },
    ])(
        'annotates the run span on $name',
        Effect.fnUntraced(function* ({ status, expected }) {
            const span = vi.fn<Tracer.Tracer['span']>((options) => Tracer.nativeTracer.span(options));
            yield* run(['tool', '--key', Redacted.make('synthetic-key')]).pipe(returning({ exitStatus: Effect.succeed(status) }), Effect.provideService(Tracer.Tracer, Tracer.make({ span })), Effect.exit);
            const [recorded] = span.mock.results;
            assertTrue(recorded?.type === 'return');
            assert.strictEqual(recorded.value.name, 'run');
            assert.deepStrictEqual(Record.fromEntries(recorded.value.attributes), expected);
        }),
    );

    it.effect.each<{ readonly name: string; readonly options: NonNullable<Parameters<typeof run>[1]>; readonly expected: Pick<ChildProcess.StandardCommand['options'], 'stdin' | 'detached' | 'forceKillAfter' | 'extendEnv'> }>([
        { name: 'unbounded defaults', options: {}, expected: { stdin: 'ignore', detached: false, forceKillAfter: undefined, extendEnv: true } },
        { name: 'bounded defaults', options: { within: Duration.seconds(2) }, expected: { stdin: 'ignore', detached: undefined, forceKillAfter: Duration.millis(100), extendEnv: true } },
        { name: 'explicit options', options: { stdin: 'pipe' as const, detached: true, extendEnv: false }, expected: { stdin: 'pipe', detached: true, forceKillAfter: undefined, extendEnv: false } },
        { name: 'explicit kill grace', options: { within: Duration.seconds(2), forceKillAfter: Duration.seconds(5) }, expected: { stdin: 'ignore', detached: undefined, forceKillAfter: Duration.seconds(5), extendEnv: true } },
    ])(
        'configures $name',
        Effect.fnUntraced(function* ({ options, expected }) {
            const { command } = yield* observeRun(['work'], options);
            assertTrue(ChildProcess.isStandardCommand(command));
            const { stdin, detached, forceKillAfter, extendEnv } = command.options;
            assert.deepStrictEqual({ stdin, detached, forceKillAfter, extendEnv }, expected);
        }),
    );

    it.effect.each([
        { name: 'stderr to stdin', routing: { from: 'stderr' as const }, expected: { from: 'stderr' as const } },
        { name: 'stdout to additional fd', routing: { to: 'fd3' as const }, expected: { to: 'fd3' as const } },
    ])(
        'keeps pipe routing ($name) and applies process defaults to each stage',
        Effect.fnUntraced(function* ({ routing, expected }) {
            const pipeline = ChildProcess.make('producer').pipe(ChildProcess.pipeTo(ChildProcess.make('consumer'), routing));
            const { command, result } = yield* observeRun(pipeline);
            assert.strictEqual(result.subject, 'producer | consumer');
            assertTrue(ChildProcess.isPipedCommand(command));
            assertTrue(ChildProcess.isStandardCommand(command.left));
            assertTrue(ChildProcess.isStandardCommand(command.right));
            assert.include(command.options, expected);
            assert.deepStrictEqual(
                [command.left.options, command.right.options],
                [
                    { stdin: 'ignore', detached: false },
                    { stdin: 'ignore', detached: false },
                ],
            );
        }),
    );

    it.effect(
        'propagates trace context of the active run span into the process',
        Effect.fnUntraced(function* () {
            const span = vi.fn<Tracer.Tracer['span']>((options) => Tracer.nativeTracer.span(options));
            const { command } = yield* observeRun(['work']).pipe(Effect.provideService(Tracer.ParentSpan, EXTERNAL), Effect.provideService(Tracer.Tracer, Tracer.make({ span })));
            assertTrue(ChildProcess.isStandardCommand(command));
            const traceparent = command.options.env?.['TRACEPARENT'];
            assertTrue(Predicate.isString(traceparent));
            const [recorded] = span.mock.results;
            assertTrue(recorded?.type === 'return');
            const propagated = HttpTraceContext.w3c(Headers.fromRecordUnsafe({ traceparent }));
            assertSome(
                Option.map(propagated, ({ traceId, spanId, sampled }) => ({ traceId, spanId, sampled })),
                { traceId: EXTERNAL.traceId, spanId: recorded.value.spanId, sampled: true },
            );
        }),
    );

    it.effect(
        'times out at the deadline, not before it, and redacts the timeout message',
        Effect.fnUntraced(function* () {
            const fiber = yield* run(['hang', Redacted.make('synthetic-token')], { within: '50 millis' }).pipe(returning({ exitStatus: Effect.never }), Effect.flip, Effect.forkChild);
            yield* TestClock.adjust('49 millis');
            assert.isUndefined(fiber.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            const result = fiber.pollUnsafe();
            assertTrue(result?._tag === 'Success');
            assertTrue(Cause.isTimeoutError(result.value));
            assert.strictEqual(result.value.message, 'hang <redacted> timed out after 50ms');
        }),
    );

    it.effect(
        'times out immediately for a negative infinite deadline',
        Effect.fnUntraced(function* () {
            const fiber = yield* run(['expired'], { within: Duration.negativeInfinity }).pipe(returning({ exitStatus: Effect.never }), Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.zero);
            const result = fiber.pollUnsafe();
            assertTrue(result?._tag === 'Success');
            assertTrue(Cause.isTimeoutError(result.value));
            assert.strictEqual(result.value.message, 'expired timed out after -Infinity');
        }),
    );

    it.layer(layer, { excludeTestServices: true })('live OS processes', (suite) => {
        suite.effect(
            'captures stdout of a successful child',
            Effect.fnUntraced(function* () {
                const result = yield* run([process.execPath, '-e', 'process.stdout.write("ok")'], LIVE_OPTIONS);
                assert.strictEqual(result.stdout, 'ok');
            }),
        );

        suite.effect(
            'preserves stdout and stderr of a failed child',
            Effect.fnUntraced(function* () {
                const error = yield* Effect.flip(run([process.execPath, '-e', 'process.stdout.write("out"); process.stderr.write("err"); process.exitCode = 7'], LIVE_OPTIONS));
                assertTrue(error._tag === 'ExitError');
                assert.deepStrictEqual({ reason: error.reason, stdout: error.stdout, stderr: error.stderr }, { reason: { _tag: 'Exited', code: 7 }, stdout: 'out', stderr: 'err' });
            }),
        );

        suite.effect(
            'reports a child terminating itself by signal',
            Effect.fnUntraced(function* () {
                const error = yield* Effect.flip(run([process.execPath, '-e', 'process.stdout.write("flushed", () => process.kill(process.pid, "SIGTERM"))'], LIVE_OPTIONS));
                assertTrue(error._tag === 'ExitError');
                assert.deepStrictEqual({ reason: error.reason, stdout: error.stdout }, { reason: { _tag: 'Signaled', signal: 'SIGTERM' }, stdout: 'flushed' });
            }),
        );

        suite.effect(
            'pipes bytes from one child to the next',
            Effect.fnUntraced(function* () {
                const pipeline = ChildProcess.make(process.execPath, ['-e', 'process.stdout.write("abc")']).pipe(ChildProcess.pipeTo(ChildProcess.make(process.execPath, ['-e', 'process.stdin.on("data", chunk => process.stdout.write(chunk.toString().toUpperCase()))'])));
                assert.strictEqual((yield* run(pipeline, LIVE_OPTIONS)).stdout, 'ABC');
            }),
        );

        suite.effect(
            'forces termination of its own child when a deadline elapses despite ignored SIGTERM',
            Effect.fnUntraced(function* () {
                const platform = yield* ChildProcessSpawner.ChildProcessSpawner;
                const observed = yield* Ref.make(Option.none<ChildProcessSpawner.ChildProcessHandle>());
                const instrumented = ChildProcessSpawner.make((command) =>
                    platform.spawn(command).pipe(
                        Effect.tap(
                            Effect.fnUntraced(function* (handle) {
                                assert.strictEqual(yield* handle.getOutputFd(3).pipe(Stream.decodeText, Stream.mkString), 'ready');
                                yield* Ref.set(observed, Option.some(handle));
                            }),
                        ),
                    ),
                );
                const child = 'process.on("SIGTERM", () => {}); const fs = require("node:fs"); fs.writeSync(3, "ready"); fs.closeSync(3); setTimeout(() => {}, 8000)';
                const error = yield* run([process.execPath, '-e', child], { ...LIVE_OPTIONS, within: '100 millis', forceKillAfter: '100 millis', additionalFds: { fd3: { type: 'output' } } }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, instrumented), Effect.flip);
                assertTrue(Cause.isTimeoutError(error));
                const handle = yield* Ref.get(observed);
                assertTrue(Option.isSome(handle));
                assert.deepStrictEqual(yield* handle.value.exitStatus, { _tag: 'Signaled', signal: 'SIGKILL' });
                assert.strictEqual(yield* handle.value.isRunning, false);
            }),
        );
    });
});
