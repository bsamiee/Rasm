import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { Array, Chunk, Duration, Effect, ErrorReporter, FileSystem, Function, MutableRef, Record, Redacted, Ref, Result, Stream, Tracer } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { Assert } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const TOKEN = Redacted.make('synthetic-token');
const sh = (script: string, ...words: readonly CommandLine.Word[]) => ['/bin/sh', '-c', script, 'sh', ...words] as const;
const isAlive = (pid: string) => Result.isSuccess(Result.try(() => process.kill(Number(pid), 0)));

// --- [TESTS] ---------------------------------------------------------------------------

suite(layer, { excludeTestServices: true })('runProcess', (it) => {
    it.effect(
        'returns what a program printed under a subject that quotes its words and hides its secrets',
        Effect.fnUntraced(function* () {
            const { subject, stdout } = yield* runProcess(sh('printf "%s|" "$@"', ' two words ', TOKEN, ''));
            assert.deepStrictEqual({ subject, stdout }, { subject: `/bin/sh -c 'printf "%s|" "$@"' sh ' two words ' <redacted> ''`, stdout: ' two words |synthetic-token||' });
        }),
    );

    it.effect(
        'reads text as a shell substitution does, without its closing newlines, and lines with the empty ones between',
        Effect.fnUntraced(function* () {
            const { stdout, text, lines } = yield* runProcess(sh(String.raw`printf ' first \n\nlast\n\n'`));
            assert.deepStrictEqual({ stdout, text, lines }, { stdout: ' first \n\nlast\n\n', text: ' first \n\nlast', lines: [' first ', '', 'last'] });
        }),
    );

    it.effect(
        'keeps the exact bytes of output that is not valid UTF-8',
        Effect.fnUntraced(function* () {
            const { stdoutBytes, stdout } = yield* runProcess(sh(String.raw`printf '\211PNG\377\000'`));
            assert.deepStrictEqual({ bytes: stdoutBytes, stdout }, { bytes: new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0xff, 0x00]), stdout: '\uFFFDPNG\uFFFD\0' });
        }),
    );

    it.effect.each([
        { name: 'stderr over stdout', script: 'echo out; echo "  not a repo" >&2; exit 7', reason: { _tag: 'Exited', code: 7 }, suffix: 'exited 7: not a repo', stdout: 'out\n', stderr: '  not a repo\n' },
        { name: 'stdout where stderr is blank', script: 'echo usage; echo " " >&2; exit 2', reason: { _tag: 'Exited', code: 2 }, suffix: 'exited 2: usage', stdout: 'usage\n', stderr: ' \n' },
        { name: 'the code alone where both are blank', script: 'echo; exit 1', reason: { _tag: 'Exited', code: 1 }, suffix: 'exited 1', stdout: '\n', stderr: '' },
        { name: 'the signal that ended it', script: 'echo partial; kill -s TERM $$', reason: { _tag: 'Signaled', signal: 'SIGTERM' }, suffix: 'signaled SIGTERM: partial', stdout: 'partial\n', stderr: '' },
    ])(
        'fails naming $name, with both streams as printed',
        Effect.fnUntraced(function* ({ script, reason, suffix, stdout, stderr }) {
            const error = yield* Effect.flip(runProcess(sh(script), { cwd: '/' }));
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual({ reason: error.reason, message: error.message, cwd: error.cwd, stdout: error.stdout, stderr: error.stderr }, { reason, message: `${error.subject} ${suffix}`, cwd: '/', stdout, stderr });
        }),
    );

    it.effect(
        'returns an exit its caller accepts, and fails any other',
        Effect.fnUntraced(function* () {
            const compare = (code: number) => runProcess(sh(`echo differ; exit ${code}`), { accepts: (result) => result.hasExitCode(0, 1) });
            const { status, text } = yield* compare(1);
            const refused = yield* Effect.flip(compare(2));
            assert.deepStrictEqual({ status, text, refused: refused._tag }, { status: { _tag: 'Exited', code: 1 }, text: 'differ', refused: 'ProcessError' });
        }),
    );

    it.effect(
        'reports a failed pipeline under the subject of all its stages',
        Effect.fnUntraced(function* () {
            const pipeline = ChildProcess.make('echo', [TOKEN]).pipe(ChildProcess.pipeTo(ChildProcess.make('cat')), ChildProcess.pipeTo(ChildProcess.make('grep', ['two words'])));
            const error = yield* Effect.flip(runProcess(pipeline));
            Assert.hasTag(error, 'ProcessError');
            const subject = "echo <redacted> | cat | grep 'two words'";
            assert.deepStrictEqual({ message: error.message, attributes: error[ErrorReporter.attributes] }, { message: `${subject} exited 1`, attributes: { 'process.command_line': subject, 'process.exit.code': 1 } });
        }),
    );

    it.effect(
        'gives a command that states no input an empty one, as nothing could ever write to it',
        Effect.fnUntraced(function* () {
            const piped = ChildProcess.make('cat').pipe(ChildProcess.pipeTo(ChildProcess.make('wc', ['-c'])));
            assert.deepStrictEqual([(yield* runProcess(['cat'])).stdout, (yield* runProcess(ChildProcess.make('cat'))).stdout, (yield* runProcess(piped)).text.trim()], ['', '', '0']);
        }, Effect.timeout('5 seconds')),
    );

    it.effect(
        'ends a program past its deadline, one that ignores the first signal too, and fails with what it had printed',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(runProcess(['/bin/sh', '-c', 'trap "" TERM; echo $$; while :; do sleep 0.05; done', TOKEN], { timeout: '300 millis', forceKillAfter: '100 millis' }));
            Assert.hasTag(error, 'ProcessError');
            const pid = error.stdout.trim();
            assert.deepStrictEqual({ reason: error.reason, message: error.message, alive: isAlive(pid) }, { reason: { _tag: 'TimedOut', after: Duration.millis(300) }, message: `${error.subject} timed out after 300ms: ${pid}`, alive: false });
            assert.isTrue(error.subject.endsWith('<redacted>'));
        }),
    );

    it.effect(
        'fails with a reason of its own where the deadline passes before the program started, and lets go of the start',
        Effect.fnUntraced(function* () {
            const released = yield* Ref.make(false);
            const silent = ChildProcessSpawner.make(() => Effect.onInterrupt(Effect.never, () => Ref.set(released, true)));
            const error = yield* runProcess(['tool'], { timeout: '50 millis' }).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, silent), Effect.flip);
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual({ reason: error.reason, message: error.message, released: yield* Ref.get(released) }, { reason: { _tag: 'StartTimedOut', after: Duration.millis(50) }, message: 'tool did not start within 50ms', released: true });
        }),
    );

    it.effect(
        'gives each stage of a ready command the options it does not state itself',
        Effect.fnUntraced(function* () {
            const folder = yield* Effect.flatMap(FileSystem.FileSystem, (fs) => Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath));
            const stage = (options: ChildProcess.CommandOptions) => ChildProcess.make('/bin/sh', ['-c', 'while read -r line; do echo "$line"; done; echo "$PWD ${GIVEN-none} ${HOME+home}"'], options);
            const pipeline = stage({ cwd: '/', stdin: undefined }).pipe(ChildProcess.pipeTo(stage({ cwd: undefined })), ChildProcess.pipeTo(stage({ env: { GIVEN: 'own' } })));
            const { lines } = yield* runProcess(pipeline, { cwd: folder, env: { GIVEN: 'given', HOME: folder } });
            assert.deepStrictEqual(lines, ['/ given home', `${folder} given home`, `${folder} own `]);
        }, Effect.timeout('5 seconds')),
    );

    it.effect(
        'ends what a program started with it, also where that program inherits an input that is no terminal',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(runProcess(sh('sleep 30 & echo $!; wait'), { stdin: 'inherit', timeout: '300 millis' }));
            Assert.hasTag(error, 'ProcessError');
            assert.isFalse(isAlive(error.stdout.trim()));
        }),
    );

    it.effect(
        'leaves a program that takes the signal the time to clean up',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const lock = `${yield* fs.makeTempDirectoryScoped()}/lock`;
            yield* Effect.flip(runProcess(sh('trap "sleep 0.4; rm $1; exit" TERM; : >"$1"; while :; do sleep 0.05; done', lock), { timeout: '300 millis' }));
            assert.isFalse(yield* fs.exists(lock));
        }),
    );

    it.effect(
        'hands over each line while the program still runs, joining a character split between two writes',
        Effect.fnUntraced(function* () {
            const labeledLines = yield* Ref.make(Chunk.empty<string>());
            const { lines } = yield* runProcess(sh(String.raw`trap 'printf "done\n"; exit' USR1; echo aside >&2; printf '\342\202'; sleep 0.1; printf '\254 %s\n' $$; while :; do sleep 0.05; done`), {
                timeout: '10 seconds',
                onLine: (line, from) =>
                    Ref.update(labeledLines, Chunk.append(`${from} ${line.replace(/\d+/v, 'PID')}`)).pipe(
                        Effect.andThen(
                            Effect.sync(() => {
                                Array.fromNullishOr(/^€ (?<pid>\d+)$/v.exec(line)?.groups?.['pid']).forEach((pid) => {
                                    process.kill(Number(pid), 'SIGUSR1');
                                });
                            }),
                        ),
                    ),
            });
            assert.deepStrictEqual({ labeledLines: Chunk.toReadonlyArray(yield* Ref.get(labeledLines)).toSorted(), last: lines.at(-1) }, { labeledLines: ['stderr aside', 'stdout done', 'stdout € PID'], last: 'done' });
        }),
    );

    it.effect(
        'ends the program once the caller fails on a line',
        Effect.fnUntraced(function* () {
            const pid = yield* Effect.flip(runProcess(sh('echo $$; while :; do sleep 0.05; done'), { onLine: Effect.fail }));
            assert.isTrue(typeof pid === 'string' && !isAlive(pid));
        }),
    );

    it.effect.each([
        { name: 'an exit', script: 'exit 0', expected: { 'process.exit.code': 0 } },
        { name: 'a refused exit', script: 'exit 9', expected: { 'process.exit.code': 9 } },
        { name: 'a signal', script: 'kill -s TERM $$', expected: { 'error.type': 'SIGTERM' } },
        { name: 'a deadline', script: 'while :; do sleep 0.05; done', expected: { 'error.type': 'TimedOut' } },
    ])(
        'states $name on its span',
        Effect.fnUntraced(function* ({ script, expected }) {
            const spans = MutableRef.make(Chunk.empty<Tracer.Span>());
            const tracer = Tracer.make({
                span: (options) => {
                    const created = Tracer.nativeTracer.span(options);
                    MutableRef.update(spans, Chunk.append(created));
                    return created;
                },
            });
            yield* runProcess(['/bin/sh', '-c', script, TOKEN], { timeout: '500 millis' }).pipe(Effect.provideService(Tracer.Tracer, tracer), Effect.exit);
            assert.deepStrictEqual(
                MutableRef.get(spans)
                    .pipe(Chunk.toReadonlyArray)
                    .map(({ name, attributes }) => ({ name, attributes: Record.fromEntries(attributes) })),
                [{ name: 'runProcess', attributes: { 'process.command_line': `/bin/sh -c '${script}' <redacted>`, ...expected } }],
            );
        }),
    );

    it.effect(
        'leaves a program that inherits a terminal its controlling terminal, which password prompts open as /dev/tty, whoever starts it',
        Effect.fnUntraced(function* () {
            const program = [process.execPath, fileURLToPath(new URL('read-terminal.ts', import.meta.url))] as const;
            const terminal = process.platform === 'darwin' ? (['bash', '-c', 'exec script -e -q /dev/null "$@" < <(exec cat 2>&-)', 'bash', ...program] as const) : (['script', '-e', '-q', '-c', yield* Effect.fromResult(CommandLine.join(program)), '/dev/null'] as const);
            const { lines } = yield* runProcess(terminal, { stdin: Stream.make('first\nsecond\n').pipe(Stream.encodeText, Stream.concat(Stream.never)), timeout: '20 seconds' });
            assert.includeMembers([...lines], ['run read first', 'yielded read second']);
        }),
    );

    it.effect(
        'passes on the platform error of a missing program, whatever its caller accepts',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(runProcess(['/missing'], { accepts: Function.constTrue }));
            Assert.hasTag(error, 'PlatformError');
            assert.strictEqual(error.reason._tag, 'NotFound');
        }),
    );
});
