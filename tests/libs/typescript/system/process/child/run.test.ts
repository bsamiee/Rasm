import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { run } from '@rasm/process/child/run';
import { Cause, Chunk, Effect, ErrorReporter, FileSystem, MutableRef, Option, Path, Record, Redacted, Ref, Schema, Stream, Tracer } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { TestClock } from 'effect/testing';
import { scriptedSpawner } from '#/scripted-spawner';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const ISOLATED = { extendEnv: false, env: {}, detached: false };
const TOKEN = Redacted.make('synthetic-token');
const SUCCEEDED = { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) } as const;

const runScripted = (target: Parameters<typeof run>[0], reply: Effect.Success<ReturnType<NonNullable<Parameters<typeof scriptedSpawner>[0]>>>, options?: Parameters<typeof run>[1]) =>
    Effect.flatMap(
        scriptedSpawner(() => Effect.succeed(reply)),
        ({ service }) => run(target, options).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, service)),
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe(run, () => {
    it.effect(
        'quotes words and redacts secrets in the subject, and decodes a character split across chunks',
        Effect.fnUntraced(function* () {
            const result = yield* runScripted(['tool', '-H', TOKEN, 'two words'], { stdout: Stream.make(new Uint8Array([0xe2, 0x82]), new Uint8Array([0xac])), stderr: 'warn' });
            assert.deepStrictEqual(result, { subject: "tool -H <redacted> 'two words'", reason: SUCCEEDED, stdout: '€', bytes: new Uint8Array([0xe2, 0x82, 0xac]), stderr: 'warn' });
        }),
    );

    it.effect(
        'reports a failed pipeline under the redacted subject of all its stages',
        Effect.fnUntraced(function* () {
            const pipeline = ChildProcess.make('producer', ['--token', TOKEN]).pipe(ChildProcess.pipeTo(ChildProcess.make('filter')), ChildProcess.pipeTo(ChildProcess.make('consumer', ['--out', 'two words'])));
            const error = yield* Effect.flip(runScripted(pipeline, { stderr: 'refused', exitStatus: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(7) } }));
            assertTrue(error._tag === 'ExitError');
            const subject = "producer --token <redacted> | filter | consumer --out 'two words'";
            assert.deepStrictEqual({ message: error.message, severity: error[ErrorReporter.severity], attributes: error[ErrorReporter.attributes] }, { message: `${subject} exited 7: refused`, severity: 'Warn', attributes: { 'process.command_line': subject, 'process.exit.code': 7 } });
        }),
    );

    it.effect(
        'returns an exit its caller accepts with its status and output, and fails any other',
        Effect.fnUntraced(function* () {
            const compare = (code: number) => runScripted(['cmp', 'a', 'b'], { stdout: 'differ', exitStatus: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(code) } }, { accepts: ({ reason }) => reason._tag === 'Exited' && reason.code <= 1 });
            const { reason, stdout } = yield* compare(1);
            const refused = yield* Effect.flip(compare(2));
            assert.deepStrictEqual([{ reason, stdout }, refused.message], [{ reason: { _tag: 'Exited', code: 1 }, stdout: 'differ' }, 'cmp a b exited 2: differ']);
        }),
    );

    it.effect.each([
        { name: 'zero exit', exitStatus: SUCCEEDED, expected: { 'process.exit.code': 0 } },
        { name: 'nonzero exit', exitStatus: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(9) }, expected: { 'process.exit.code': 9 } },
        { name: 'signal', exitStatus: { _tag: 'Signaled', signal: 'SIGTERM' }, expected: { 'error.type': 'SIGTERM' } },
    ] as const)(
        'annotates its span on $name',
        Effect.fnUntraced(function* ({ exitStatus, expected }) {
            const spans = MutableRef.make(Chunk.empty<Tracer.Span>());
            const tracer = Tracer.make({
                span: (options) => {
                    const created = Tracer.nativeTracer.span(options);
                    MutableRef.update(spans, Chunk.append(created));
                    return created;
                },
            });
            yield* runScripted(['tool', '--key', TOKEN], { exitStatus }).pipe(Effect.provideService(Tracer.Tracer, tracer), Effect.exit);
            assert.deepStrictEqual(
                Array.from(MutableRef.get(spans), ({ attributes }) => Record.fromEntries(attributes)),
                [{ 'process.command_line': 'tool --key <redacted>', ...expected }],
            );
        }),
    );

    it.effect(
        'times out at its deadline and no earlier, redacting the message',
        Effect.fnUntraced(function* () {
            const fiber = yield* runScripted(['hang', TOKEN], { stdout: Stream.never }, { within: '50 millis' }).pipe(Effect.flip, Effect.forkChild);
            yield* TestClock.adjust('49 millis');
            assert.isUndefined(fiber.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            const exit = fiber.pollUnsafe();
            assertTrue(exit?._tag === 'Success');
            assertTrue(Cause.isTimeoutError(exit.value));
            assert.strictEqual(exit.value.message, 'hang <redacted> timed out after 50ms');
        }),
    );

    it.layer(layer, { excludeTestServices: true })('operating system', (suite) => {
        suite.effect(
            'keeps the exact bytes of output that is not valid UTF-8',
            Effect.fnUntraced(function* () {
                const { bytes, stdout, stderr } = yield* run([process.execPath, '-e', 'process.stderr.write("note"); process.stdout.write(Uint8Array.of(0x89, 0x50, 0x4e, 0x47, 0xff, 0x00))'], ISOLATED);
                assert.deepStrictEqual({ bytes, stdout, stderr }, { bytes: new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0xff, 0x00]), stdout: '\uFFFDPNG\uFFFD\0', stderr: 'note' });
            }),
        );

        suite.effect.each([
            { name: 'stderr over stdout after an exit', output: { stdout: 'out line', stderr: '  fatal: not a repo \n', end: 'process.exitCode = 7' }, reason: { _tag: 'Exited', code: 7 }, suffix: 'exited 7: fatal: not a repo' },
            { name: 'stdout when stderr is blank', output: { stdout: '  usage error \n', stderr: '  \t\n ', end: 'process.exitCode = 2' }, reason: { _tag: 'Exited', code: 2 }, suffix: 'exited 2: usage error' },
            { name: 'the code alone when both streams are blank', output: { stdout: ' \t\n ', stderr: ' \n ', end: 'process.exitCode = 1' }, reason: { _tag: 'Exited', code: 1 }, suffix: 'exited 1' },
            { name: 'the signal and stderr after a kill', output: { stdout: 'partial', stderr: ' out of memory ', end: 'process.kill(process.pid, "SIGTERM")' }, reason: { _tag: 'Signaled', signal: 'SIGTERM' }, suffix: 'signaled SIGTERM: out of memory' },
        ] as const)(
            'names $name, keeping both streams untrimmed',
            Effect.fnUntraced(function* ({ output, reason, suffix }) {
                const error = yield* run([process.execPath, '-e', `process.stdout.write(${encodeJson(output.stdout)}, () => process.stderr.write(${encodeJson(output.stderr)}, () => { ${output.end}; }))`], ISOLATED).pipe(Effect.flip);
                assertTrue(error._tag === 'ExitError');
                assert.deepStrictEqual({ reason: error.reason, stdout: error.stdout, stderr: error.stderr, message: error.message }, { reason, stdout: output.stdout, stderr: output.stderr, message: `${error.subject} ${suffix}` });
            }),
        );

        suite.effect(
            'copies only the named pipeline stream and starts the first stage at EOF',
            Effect.fnUntraced(function* () {
                const pipeline = ChildProcess.make(process.execPath, ['-e', 'process.stdin.resume(); process.stdin.on("end", () => { process.stdout.write("dropped"); process.stderr.write("piped") })'], ISOLATED).pipe(
                    ChildProcess.pipeTo(ChildProcess.make(process.execPath, ['-e', 'process.stdin.pipe(process.stdout)'], ISOLATED), { from: 'stderr' }),
                );
                assert.strictEqual((yield* run(pipeline)).stdout, 'piped');
            }),
        );

        suite.effect(
            'kills a child that ignores SIGTERM once its deadline passes',
            Effect.fnUntraced(function* () {
                const platform = yield* ChildProcessSpawner.ChildProcessSpawner;
                const started = yield* Ref.make(Option.none<ChildProcessSpawner.ChildProcessHandle>());
                const ready = 3;
                const awaitingReady = ChildProcessSpawner.make((command) => platform.spawn(command).pipe(Effect.tap((handle) => handle.getOutputFd(ready).pipe(Stream.runDrain, Effect.andThen(Ref.set(started, Option.some(handle)))))));
                const error = yield* run([process.execPath, '-e', `process.on("SIGTERM", () => {}); require("node:fs").closeSync(${ready}); setTimeout(() => {}, 60_000)`], { extendEnv: false, env: {}, within: '100 millis', additionalFds: { [ChildProcess.fdName(ready)]: { type: 'output' as const } } }).pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, awaitingReady),
                    Effect.flip,
                );
                assertTrue(Cause.isTimeoutError(error));
                const handle = yield* Effect.fromOption(yield* Ref.get(started));
                assert.deepStrictEqual(yield* handle.exitStatus, { _tag: 'Signaled', signal: 'SIGKILL' });
            }),
        );

        suite.effect(
            'passes on the platform error of a missing executable',
            Effect.fnUntraced(function* () {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const cwd = yield* fs.makeTempDirectoryScoped();
                const error = yield* Effect.flip(run([path.join(cwd, 'missing')], ISOLATED));
                assertTrue(error._tag === 'PlatformError');
                assert.strictEqual(error.reason._tag, 'NotFound');
            }),
        );
    });
});
