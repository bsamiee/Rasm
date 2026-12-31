import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it, vi } from '@effect/vitest';
import { inheritProcess } from '@rasm/process/inherit';
import { runProcess } from '@rasm/process/run';
import { Bytes, Chunk, Deferred, Duration, Effect, ErrorReporter, Exit, Fiber, FileSystem, Function, Latch, MutableRef, Predicate, Record, Redacted, Ref, Schema, Sink, Stream, Struct, Tracer } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Assert, TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const DEADLINE = Duration.seconds(1);
const TOKEN = Redacted.make('synthetic-token');

const processId = Schema.decodeEffect(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(1)));
const sh = (script: string, ...words: readonly CommandLine.Word[]) => ['/bin/sh', '-c', script, 'sh', ...words] as const;

const signal = (pid: number, name: 'SIGKILL' | 0) =>
    Effect.try({ try: () => process.kill(pid, name), catch: (cause) => ({ pid, signal: name, cause }) }).pipe(
        Effect.catchIf(
            ({ cause }) => Predicate.hasProperty(cause, 'code') && cause.code === 'ESRCH',
            () => Effect.succeed(false),
        ),
        Effect.orDie,
    );

const watch = (line: string) => Effect.acquireRelease(processId(line), (pid, outcome) => (Exit.isFailure(outcome) ? signal(pid, 'SIGKILL') : Effect.void));

const runPastDeadline = Effect.fnUntraced(
    function* (command: ReturnType<typeof sh>, options: ChildProcess.CommandOptions = {}) {
        const ready = yield* Deferred.make<string>();
        const running = yield* runProcess(command, { ...options, timeout: DEADLINE, onLine: (line) => Effect.asVoid(Deferred.succeed(ready, line)) }).pipe(Effect.flip, Effect.forkChild);
        const pid = yield* Effect.flatMap(Deferred.await(ready), watch);
        yield* TestClock.adjust(DEADLINE);
        const error = yield* Fiber.join(running);
        Assert.hasTag(error, 'ProcessError');
        assert.isFalse(yield* signal(pid, 0));
        return { error, pid };
    },
    Effect.provide(TestClock.layer()),
    Effect.timeout('10 seconds'),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('runProcess', (suite) => {
    // --- [OUTPUT]

    suite.effect(
        'quotes empty and spaced arguments and redacts the subject without changing argv',
        Effect.fnUntraced(function* () {
            const { subject, stdout } = yield* runProcess(sh('printf "%s|" "$@"', ' two words ', TOKEN, ''));
            assert.deepStrictEqual({ subject, stdout }, { subject: `/bin/sh -c 'printf "%s|" "$@"' sh ' two words ' <redacted> ''`, stdout: ' two words |synthetic-token||' });
        }),
    );

    suite.effect(
        'removes trailing newlines from text and keeps empty lines between words',
        Effect.fnUntraced(function* () {
            const { stdout, text, lines } = yield* runProcess(sh(String.raw`printf ' first \n\nlast\n\n'`));
            assert.deepStrictEqual({ stdout, text, lines }, { stdout: ' first \n\nlast\n\n', text: ' first \n\nlast', lines: [' first ', '', 'last'] });
        }),
    );

    suite.effect(
        'keeps the exact bytes of output that is not valid UTF-8',
        Effect.fnUntraced(function* () {
            const { stdoutBytes, stdout } = yield* runProcess(sh(String.raw`printf '\211PNG\377\000'`));
            assert.deepStrictEqual({ bytes: stdoutBytes, stdout }, { bytes: new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0xff, 0x00]), stdout: '\uFFFDPNG\uFFFD\0' });
        }),
    );

    suite.effect(
        'captures both output pipes through their final bytes when each fills its pipe',
        Effect.fnUntraced(function* () {
            const length = 256 * 1024;
            const { stdout, stderr } = yield* runProcess([process.execPath, '-e', 'const length = Number(process.argv[1]); process.stdout.write("o".repeat(length) + "out"); process.stderr.write("e".repeat(length) + "err");', String(length)], { timeout: '10 seconds' });
            assert.strictEqual(stdout, `${'o'.repeat(length)}out`);
            assert.strictEqual(stderr, `${'e'.repeat(length)}err`);
        }),
    );

    suite.effect(
        'delivers live stdout while retaining only stderr on a refused exit',
        Effect.fnUntraced(function* () {
            const observed = yield* Deferred.make<string>();
            const error = yield* Effect.flip(
                runProcess(sh('echo compiled crate; read -r line; echo "link failed after $line" >&2; exit 7'), {
                    capture: ['stderr'],
                    stdin: observed.pipe(Deferred.await, Stream.fromEffect, Stream.encodeText),
                    onLine: (line, from) => (from === 'stdout' ? Effect.asVoid(Deferred.succeed(observed, `${line}\n`)) : Effect.void),
                    timeout: '10 seconds',
                }),
            );
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual(Struct.pick(error, ['reason', 'stdout', 'stderr']), { reason: { _tag: 'Exited', code: 7 }, stdout: '', stderr: 'link failed after compiled crate\n' });
        }),
    );

    suite.effect(
        'hands over each line while the program still runs, joining a character split between two writes',
        Effect.fnUntraced(function* () {
            const ready = yield* Deferred.make<void>();
            const seen = yield* Ref.make(Struct.Record(['stdout', 'stderr'], Chunk.empty<string>()));
            const { lines } = yield* runProcess(sh(String.raw`printf 'ready\n\342\202'; echo aside >&2; cat; printf '\254\ndone'`), {
                stdin: Deferred.await(ready).pipe(Effect.as(Stream.empty), Stream.unwrap),
                timeout: '10 seconds',
                onLine: (line, from) => Ref.update(seen, (streams) => ({ ...streams, [from]: Chunk.append(streams[from], line) })).pipe(Effect.andThen(from === 'stdout' && line === 'ready' ? Deferred.succeed(ready, undefined) : Effect.void), Effect.asVoid),
            });
            assert.deepStrictEqual(Record.map(yield* Ref.get(seen), Chunk.toReadonlyArray), { stderr: ['aside'], stdout: ['ready', '€', 'done'] });
            assert.deepStrictEqual(lines, ['ready', '€', 'done']);
        }),
    );

    // --- [FAILURES]

    suite.effect.each([
        { name: 'stderr over stdout', script: 'echo out; echo "  not a repo" >&2; exit 7', reason: { _tag: 'Exited', code: 7 }, suffix: 'exited 7: not a repo', stdout: 'out\n', stderr: '  not a repo\n' },
        { name: 'stdout where stderr is blank', script: 'echo usage; echo " " >&2; exit 2', reason: { _tag: 'Exited', code: 2 }, suffix: 'exited 2: usage', stdout: 'usage\n', stderr: ' \n' },
        { name: 'the code alone where both are blank', script: 'echo; exit 1', reason: { _tag: 'Exited', code: 1 }, suffix: 'exited 1', stdout: '\n', stderr: '' },
        { name: 'the signal that ended it', script: 'echo partial; kill -s TERM $$', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, suffix: 'signaled SIGTERM: partial', stdout: 'partial\n', stderr: '' },
    ] as const)(
        'fails naming $name, with both streams as printed',
        Effect.fnUntraced(function* ({ script, reason, suffix, stdout, stderr }) {
            const error = yield* Effect.flip(runProcess(sh(script), { cwd: '/' }));
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual({ ...Struct.pick(error, ['reason', 'cwd', 'stdout', 'stderr']), message: error.message }, { reason, message: `${error.subject} ${suffix}`, cwd: '/', stdout, stderr });
        }),
    );

    suite.effect(
        'accepts the requested nonzero status and rejects its neighbor',
        Effect.fnUntraced(function* () {
            const compare = (code: number) => runProcess(sh(String.raw`printf 'change\n'; printf 'warning\n' >&2; exit "$1"`, `${code}`), { capture: ['stderr'], accepts: (result) => result.hasExitCode(0, 1) });
            const { status, stdoutBytes, stderr } = yield* compare(1);
            const error = yield* Effect.flip(compare(2));
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual({ status, stdoutBytes, stderr, reason: error.reason }, { status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) }, stdoutBytes: new Uint8Array(), stderr: 'warning\n', reason: { _tag: 'Exited', code: 2 } });
        }),
    );

    suite.effect(
        'passes on the platform error of a missing program, whatever its caller accepts',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(runProcess(['/missing'], { accepts: Function.constTrue }));
            Assert.hasTag(error, 'PlatformError');
            assert.strictEqual(error.reason._tag, 'NotFound');
        }),
    );

    // --- [PIPELINES]

    suite.effect(
        'reports all pipeline stages with the final stage’s working directory',
        Effect.fnUntraced(function* () {
            const cwd = import.meta.dirname;
            const pipeline = ChildProcess.make('echo', [TOKEN]).pipe(ChildProcess.pipeTo(ChildProcess.make('cat')), ChildProcess.pipeTo(ChildProcess.make('grep', ['two words'], { cwd })));
            const error = yield* Effect.flip(runProcess(pipeline, { cwd: '/' }));
            Assert.hasTag(error, 'ProcessError');
            const subject = "echo <redacted> | cat | grep 'two words'";
            assert.deepStrictEqual({ message: error.message, attributes: error[ErrorReporter.attributes] }, { message: `${subject} exited 1`, attributes: { 'process.command_line': subject, 'process.working_directory': cwd, 'process.exit.code': 1 } });
        }),
    );

    suite.effect(
        'closes unspecified stdin for argv, commands and pipelines',
        Effect.fnUntraced(function* () {
            const piped = ChildProcess.make('cat').pipe(ChildProcess.pipeTo(ChildProcess.make('wc', ['-c'])));
            assert.deepStrictEqual([(yield* runProcess(['cat'])).stdout, (yield* runProcess(ChildProcess.make('cat'))).stdout, (yield* runProcess(piped)).text.trim()], ['', '', '0']);
        }, Effect.timeout('5 seconds')),
    );

    suite.effect(
        'delivers EOF on every unconnected input pipe',
        Effect.fnUntraced(function* () {
            const command = ChildProcess.make('/bin/sh', ['-c', 'cat && cat <&3 && cat <&4 && echo eof'], { stdin: { stream: 'pipe' }, additionalFds: { fd3: { type: 'input' }, fd4: { type: 'duplex' } } });
            const { stdout } = yield* runProcess(command, { timeout: '5 seconds' });
            assert.strictEqual(stdout, 'eof\n');
        }),
    );

    suite.effect(
        'closes and drains a layer duplex descriptor alongside runner and stage inputs',
        Effect.fnUntraced(function* () {
            vi.stubEnv('PARENT', 'ambient');
            const report = yield* Ref.make('');
            const sink = Sink.mapEffect(Sink.map(Sink.collect<Uint8Array>(), Bytes.concat), (bytes) => Effect.as(Ref.set(report, new TextDecoder().decode(bytes)), bytes));
            const inherited = inheritProcess({ cwd: '/', env: { PATH: process.env['PATH'] }, extendEnv: false, additionalFds: { fd3: { type: 'duplex', sink } } });
            const direct = yield* runProcess(sh('cat <&3 && printf direct >&3 && printf done'), { timeout: '5 seconds' }).pipe(Effect.provide(inherited));
            assert.deepStrictEqual([direct.stdout, yield* Ref.get(report)], ['done', 'direct']);
            const input = (text: string) => ({ type: 'input', stream: Stream.encodeText(Stream.succeed(text)) }) as const;
            const command = ChildProcess.make('/bin/sh', ['-c', 'cat <&3 && printf report >&3 && cat <&4 && cat <&5 && printf "done$PARENT"'], { additionalFds: { fd05: input('stage ') } });
            const { stdout, cwd } = yield* runProcess(command, { additionalFds: { fd4: input('run '), fd5: input('overridden ') }, timeout: '5 seconds' }).pipe(Effect.provide(inherited));
            assert.deepStrictEqual([stdout, cwd, yield* Ref.get(report)], ['run stage done', '/', 'report']);
        }),
    );

    suite.effect(
        'applies defaults independently to each pipeline stage',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
            const stage = (options: ChildProcess.CommandOptions) => ChildProcess.make('/bin/sh', ['-c', 'cat && echo "$PWD ${GIVEN-none} ${HOME+home}"'], options);
            const pipeline = stage({ cwd: '/', stdin: undefined }).pipe(ChildProcess.pipeTo(stage({ cwd: undefined })), ChildProcess.pipeTo(stage({ env: { GIVEN: 'own', PATH: process.env['PATH'] } })));
            const { lines } = yield* runProcess(pipeline, { cwd: folder, env: { GIVEN: 'given', HOME: folder } });
            assert.deepStrictEqual(lines, ['/ given home', `${folder} given home`, `${folder} own `]);
        }, Effect.timeout('5 seconds')),
    );

    suite.effect(
        'routes an inner pipe over a numeric descriptor default and keeps the receiver’s stdin and report separate',
        Effect.fnUntraced(function* () {
            const source = ChildProcess.make('echo', ['upstream'], { stdin: 'ignore' });
            const relay = ChildProcess.make('/bin/sh', ['-c', 'read -r line && echo "relayed $line" >&5']);
            const report = yield* Ref.make('');
            const sink = Sink.mapEffect(Sink.map(Sink.collect<Uint8Array>(), Bytes.concat), (bytes) => Effect.as(Ref.set(report, new TextDecoder().decode(bytes)), bytes));
            const receiver = ChildProcess.make('/bin/sh', ['-c', 'cat <&3 && cat >&4'], { additionalFds: { fd4: { type: 'output', sink } } });
            const pipeline = ChildProcess.pipeTo(source, ChildProcess.pipeTo(relay, receiver, { from: 'fd5', to: 'fd3' }));
            const { stdout, stderr } = yield* runProcess(pipeline, { stdin: Stream.encodeText(Stream.make('independent\n')), additionalFds: { fd05: 2 }, timeout: '5 seconds' });
            assert.deepStrictEqual({ stdout, stderr, report: yield* Ref.get(report) }, { stdout: 'relayed upstream\n', stderr: '', report: 'independent\n' });
        }),
    );

    suite.effect(
        'feeds stderr to a downstream process when the default stderr policy ignores it',
        Effect.fnUntraced(function* () {
            const source = ChildProcess.make('/bin/sh', ['-c', String.raw`printf 'diagnostic\n' >&2`]);
            const { stdout, stderr } = yield* runProcess(ChildProcess.pipeTo(source, ChildProcess.make('cat'), { from: 'stderr' }), { stderr: 'ignore', timeout: '5 seconds' });
            assert.deepStrictEqual({ stdout, stderr }, { stdout: 'diagnostic\n', stderr: '' });
        }),
    );

    // --- [DEADLINES]

    suite.effect.each([
        { name: 'a child that ignores TERM', script: 'trap "" TERM; echo $$; exec sleep 30', options: { forceKillAfter: '100 millis' } },
        { name: 'a descendant when the child inherits nonterminal input', script: `trap 'wait "$child"; exit' TERM; sleep 30 & child=$!; echo "$child"; wait "$child"`, options: { stdin: 'inherit' } },
    ] as const)(
        'stops $name and keeps output from before the deadline',
        Effect.fnUntraced(function* ({ script, options }) {
            const { error, pid } = yield* runPastDeadline(sh(script), options);
            assert.deepStrictEqual({ reason: error.reason, stdout: error.stdout }, { reason: { _tag: 'TimedOut', after: DEADLINE }, stdout: `${pid}\n` });
        }),
    );

    suite.effect(
        'reports a start timeout when dispatch is acknowledged only during interruption',
        Effect.fnUntraced(
            function* () {
                const started = yield* Deferred.make<void>();
                const dispatched = yield* Latch.make();
                const silent = ChildProcessSpawner.make(() =>
                    Deferred.succeed(started, undefined).pipe(
                        Effect.andThen(Effect.never),
                        Effect.onInterrupt(() => dispatched.open),
                    ),
                );
                const running = yield* runProcess(['tool'], { timeout: DEADLINE, isDispatched: () => dispatched.isOpen() }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, silent), Effect.flip, Effect.forkChild);
                yield* Deferred.await(started);
                const tick = Duration.millis(1);
                yield* TestClock.adjust(Duration.subtract(DEADLINE, tick));
                assert.isUndefined(running.pollUnsafe());
                yield* TestClock.adjust(tick);
                const error = yield* Fiber.join(running);
                Assert.hasTag(error, 'ProcessError');
                assert.deepStrictEqual({ reason: error.reason, dispatched: dispatched.isOpen() }, { reason: { _tag: 'StartTimedOut', after: DEADLINE }, dispatched: true });
            },
            Effect.provide(TestClock.layer()),
            Effect.timeout('5 seconds'),
        ),
    );

    suite.effect(
        'allows cleanup after TERM before escalating to KILL',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const lock = `${yield* fs.makeTempDirectoryScoped()}/lock`;
            const { error, pid } = yield* runPastDeadline(sh(`trap 'sleep 0.4; rm "$1"; exit' TERM; sleep 30 & : >"$1" && echo "$!"; wait`, lock));
            assert.strictEqual(error.stdout, `${pid}\n`);
            assert.isFalse(yield* fs.exists(lock));
        }),
    );

    // --- [INTERRUPTION]

    suite.effect(
        'ends the program once the caller fails on a line',
        Effect.fnUntraced(function* () {
            const line = yield* Effect.flip(runProcess(sh('echo $$; exec sleep 30'), { onLine: Effect.fail }));
            Assert.isString(line);
            const pid = yield* watch(line);
            assert.isFalse(yield* signal(pid, 0));
        }),
    );

    suite.effect(
        'reaps the child when its caller is interrupted while waiting for output',
        Effect.fnUntraced(function* () {
            const ready = yield* Deferred.make<string>();
            const running = yield* Effect.forkChild(runProcess(sh('echo $$; exec sleep 30'), { onLine: (line) => Effect.asVoid(Deferred.succeed(ready, line)) }));
            const pid = yield* Deferred.await(ready).pipe(Effect.timeout('5 seconds'), Effect.flatMap(watch));
            yield* Fiber.interrupt(running);
            Assert.hasInterruptsOnly(yield* Fiber.await(running));
            assert.isFalse(yield* signal(pid, 0));
        }),
    );

    // --- [TRACING]

    suite.effect.each([
        { name: 'an exit', script: 'exit 0', expected: { 'process.exit.code': 0 } },
        { name: 'a refused exit', script: 'exit 9', expected: { 'process.exit.code': 9 } },
        { name: 'a signal', script: 'kill -s TERM $$', expected: { 'error.type': 'SIGTERM' } },
        { name: 'a deadline', script: 'echo $$; exec sleep 30', deadline: true, expected: { 'error.type': 'TimedOut' } },
    ])(
        'states $name on its span',
        Effect.fnUntraced(function* ({ script, deadline, expected }) {
            const spans = MutableRef.make(Chunk.empty<Tracer.Span>());
            const tracer = Tracer.make({
                span: (options) => {
                    const created = Tracer.nativeTracer.span(options);
                    MutableRef.update(spans, Chunk.append(created));
                    return created;
                },
            });
            const command = sh(script, TOKEN);
            const run = deadline === true ? Effect.asVoid(runPastDeadline(command)) : Effect.asVoid(Effect.exit(runProcess(command)));
            yield* Effect.provideService(run, Tracer.Tracer, tracer);
            const commands = Chunk.filter(MutableRef.get(spans), ({ name }) => name === 'runProcess');
            assert.deepStrictEqual(
                Array.from(commands, ({ attributes }) => Record.fromEntries(attributes)),
                [{ 'process.command_line': `/bin/sh -c '${script}' sh <redacted>`, ...expected }],
            );
        }),
    );

    // --- [TERMINALS]

    suite.effect(
        'keeps the controlling terminal for runProcess and direct commands',
        Effect.fnUntraced(function* () {
            const program = [process.execPath, fileURLToPath(new URL('read-terminal.ts', import.meta.url))] as const;
            const terminal = process.platform === 'darwin' ? (['bash', '-c', 'exec script -e -q /dev/null "$@" < <(exec cat 2>&-)', 'bash', ...program] as const) : (['script', '-e', '-q', '-c', yield* Effect.fromResult(CommandLine.join(program)), '/dev/null'] as const);
            const { lines } = yield* runProcess(terminal, { stdin: Stream.make('first\nsecond\n').pipe(Stream.encodeText, Stream.concat(Stream.never)), timeout: '20 seconds' });
            assert.includeMembers([...lines], ['run read first', 'yielded 0 read second']);
        }),
    );
});
