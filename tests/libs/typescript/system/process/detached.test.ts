import { convertProcessSignalToExitCode } from 'node:util';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { DetachedProcess } from '@rasm/process/detached';
import { runProcess } from '@rasm/process/run';
import { Clock, DateTime, Effect, Exit, Fiber, FileSystem, Redacted, Result, Schedule, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { Assert } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const GRACE = { forceKillAfter: '300 millis' } as const;
const READY = ': > "$1.ready"';
const SERVE = 'while :; do sleep 0.05; done';
const WAIT = 'while [ ! -e "$1.release" ]; do sleep 0.05; done';
const encode = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const decodeReceipt = Schema.decodeUnknownEffect(DetachedProcess);
const temporary = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* fs.makeTempDirectoryScoped().pipe(Effect.flatMap(fs.realPath));
    return { fs, root };
});

// --- [OBSERVATION]

const observe = (pid: number) => runProcess(['ps', '-p', String(pid), '-o', 'ppid=,stat='], { accepts: (result) => result.hasExitCode(0, 1) }).pipe(Effect.map(({ text }) => text.trim().split(/\s+/v)));
const alive = (pid: number) => Effect.map(observe(pid), ([, status]) => status !== undefined && !status.startsWith('Z'));
const poll = <A, E, R>(sample: Effect.Effect<A, E, R>, until: (value: A) => boolean) => sample.pipe(Effect.repeat({ until, schedule: Schedule.spaced('20 millis') }), Effect.timeout('10 seconds'));
const awaitFile = (path: string) => FileSystem.FileSystem.use((fs) => poll(fs.exists(path), Boolean));
const exit = (child: DetachedProcess) => child.wait().pipe(Effect.timeout('5 seconds'), Effect.flatMap(Effect.fromOption));

// --- [LIFETIME]

const launch = Effect.fnUntraced(function* (script: string) {
    const { fs, root } = yield* temporary;
    const marker = `${root}/signal`;
    const command = ChildProcess.make('/bin/sh', ['-c', script, 'sh', marker]);
    const child = yield* Effect.acquireRelease(DetachedProcess.start(command, `${root}/two words`), ({ pid }) => Effect.sync(() => Result.try(() => process.kill(-pid, 'SIGKILL'))));
    yield* awaitFile(`${marker}.ready`);
    return { child, fs, marker };
});

const orphan = Effect.gen(function* () {
    const { child, fs } = yield* launch(`${READY}; exec sleep 30`);
    const [parent] = yield* observe(child.pid);
    const pid = Number(parent);
    assert.isAbove(pid, 1);
    yield* Effect.sync(() => process.kill(pid, 'SIGKILL'));
    assertNone(yield* child.wait().pipe(Effect.timeout('5 seconds')));
    assert.isTrue(yield* alive(child.pid));
    return { child, fs };
});

const run = ([command, ...args]: readonly [string, ...string[]], { stdin }: { readonly stdin: string }) =>
    ChildProcess.make(command, args, { stdin: Stream.encodeText(Stream.succeed(stdin)), stdout: 'ignore' }).pipe(
        Effect.flatMap(({ exitCode, stderr }) => Effect.all({ exitCode, stderr: Stream.mkString(Stream.decodeText(stderr)) }, { concurrency: 'unbounded' })),
        Effect.scoped,
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('DetachedProcess', (suite) => {
    // --- [LAUNCH]

    suite.effect(
        'refuses a missing executable and lets a real program exit 127 in the same folder',
        Effect.fnUntraced(function* () {
            const { fs, root } = yield* temporary;
            const folder = `${root}/job`;
            const failure = yield* Effect.flip(DetachedProcess.start(ChildProcess.make(`${root}/missing`), folder));
            Assert.hasTag(failure, 'ProcessError');
            Assert.hasTag(failure.reason, 'Exited');
            const child = yield* DetachedProcess.start(ChildProcess.make('/bin/sh', ['-c', 'exit 127']), folder);
            assert.strictEqual((yield* exit(child)).code, 127);
            yield* child.stop(GRACE);
            assert.isFalse(yield* fs.exists(folder));
        }),
    );

    suite.effect.each([
        { mode: 'replacing', options: { env: { MESSAGE: Redacted.make('sent'), PATH: '' } }, path: '' },
        { mode: 'extending', options: { env: { MESSAGE: Redacted.make('sent'), VITEST: undefined }, extendEnv: true }, path: process.env['PATH'] },
    ])(
        'preserves direct arguments when $mode the worker environment',
        Effect.fnUntraced(function* ({ options, path }) {
            const { fs, root } = yield* temporary;
            const args = ['-p', 'JSON.stringify([process.argv.slice(1), process.env.MESSAGE, process.env.PATH, process.env.VITEST])', '--', '', 'a b', Redacted.make('$HOME\n*')];
            const child = yield* DetachedProcess.start(ChildProcess.make(process.execPath, args, options), `${root}/job`);
            assert.strictEqual((yield* exit(child)).code, 0);
            assert.strictEqual(yield* fs.readFileString(child.stdout), `${yield* encode([['', 'a b', '$HOME\n*'], 'sent', path, null])}\n`);
        }),
    );

    suite.effect(
        'preserves shell operands from $1 and captures both logs relative to the working directory',
        Effect.fnUntraced(function* () {
            const { fs, root } = yield* temporary;
            const command = ChildProcess.make('printf "%s|" "$0" "$@"; pwd >&2', ['a b', '$(pwd)', ''], { cwd: root, shell: '/bin/sh', stdout: 'ignore', stderr: 'ignore' });
            const child = yield* DetachedProcess.start(command, 'two words');
            assert.strictEqual(child.folder, `${root}/two words`);
            assert.strictEqual((yield* exit(child)).code, 0);
            assert.deepStrictEqual([yield* fs.readFileString(child.stdout), yield* fs.readFileString(child.stderr)], ['/bin/sh|a b|$(pwd)||', `${root}\n`]);
        }),
    );

    // --- [RECEIPTS]

    suite.effect(
        'rejects a second launch until release and protects its receipt once it owns the folder',
        Effect.fnUntraced(function* () {
            const { child, fs } = yield* launch(`echo first; ${READY}; exec sleep 30`);
            const start = DetachedProcess.start(ChildProcess.make('/bin/sh', ['-c', 'echo second']), child.folder);
            const failure = yield* Effect.flip(start);
            Assert.hasTag(failure, 'ProcessError');
            Assert.hasTag(failure.reason, 'Exited');
            yield* child.signal('SIGKILL');
            assert.strictEqual((yield* exit(child)).code, convertProcessSignalToExitCode('SIGKILL'));
            assert.strictEqual(yield* fs.readFileString(child.stdout), 'first\n');
            yield* child.release();
            assertNone(yield* DetachedProcess.read(child.folder));
            const replacement = yield* start;
            assertNone(yield* child.wait());
            yield* child.release();
            assertSome(yield* DetachedProcess.read(child.folder), replacement);
            assert.strictEqual((yield* exit(replacement)).code, 0);
            assert.strictEqual(yield* fs.readFileString(replacement.stdout), 'second\n');
        }),
    );

    suite.effect(
        'keeps a second waiter across interruption, pause and resume after reattachment',
        Effect.fnUntraced(function* () {
            const { child, fs } = yield* launch(`exec 3>&2 2>/dev/null; trap 'echo out; echo err >&3; exit 7' USR2; ${READY}; ${SERVE}`);
            const attached = yield* DetachedProcess.read(child.folder).pipe(Effect.flatMap(Effect.fromOption));
            const cancelled = yield* Effect.forkChild(child.wait());
            const waiting = yield* Effect.forkChild(exit(attached));
            yield* attached.signal('SIGSTOP');
            yield* poll(observe(child.pid), ([, status]) => status?.startsWith('T') === true);
            yield* Fiber.interrupt(cancelled);
            assert.isTrue(Exit.hasInterrupts(yield* Fiber.await(cancelled)));
            yield* attached.signal('SIGCONT');
            yield* attached.signal('SIGUSR2');
            const result = yield* Fiber.join(waiting);
            assert.strictEqual(result.code, 7);
            assert.isTrue(DateTime.between(result.end, { minimum: attached.start, maximum: yield* DateTime.now }));
            assertSome(yield* attached.wait(), result);
            assert.deepStrictEqual([yield* fs.readFileString(attached.stdout), yield* fs.readFileString(attached.stderr)], ['out\n', 'err\n']);
        }),
    );

    // --- [SHUTDOWN]

    suite.effect(
        'passes a stop command to another runner and removes the surviving child of an exited leader',
        Effect.fnUntraced(function* () {
            const { child, fs, marker } = yield* launch(`trap '' TERM HUP; sleep 30 & printf '%s' "$!" > "$1.member"; ${READY}; ${WAIT}`);
            const member = Number(yield* fs.readFileString(`${marker}.member`));
            yield* fs.writeFileString(`${marker}.release`, '');
            assert.strictEqual((yield* exit(child)).code, 0);
            assert.isTrue(yield* alive(member));
            const refused = child.stop({ ...GRACE, run: (_, input) => run([process.execPath, '-e', 'process.stdin.resume(); process.exitCode = 42'], input) });
            const failure = yield* Effect.flip(refused);
            Assert.hasTag(failure, 'ProcessError');
            assert.deepStrictEqual(failure.reason, { _tag: 'Exited', code: 42 });
            assert.isTrue(yield* alive(member));
            assert.isTrue(yield* fs.exists(child.folder));
            yield* child.stop({ ...GRACE, run }).pipe(Effect.timeout('5 seconds'));
            assert.isFalse(yield* alive(member));
            assert.isFalse(yield* fs.exists(child.folder));
        }),
    );

    suite.effect(
        'waits for TERM cleanup before concurrent release and stop with infinite grace remove the record',
        Effect.fnUntraced(function* () {
            const { child, fs, marker } = yield* launch(`trap ': > "$1.asked"; ${WAIT}; : > "$1.cleaned"; exit' TERM; ${READY}; ${SERVE}`);
            const stopping = yield* Effect.all([child.release(), child.stop({ forceKillAfter: 'Infinity' })], { concurrency: 'unbounded' }).pipe(Effect.forkChild);
            yield* awaitFile(`${marker}.asked`);
            assertSome(yield* DetachedProcess.read(child.folder), child);
            yield* fs.writeFileString(`${marker}.release`, '');
            yield* Fiber.join(stopping).pipe(Effect.timeout('5 seconds'));
            assert.isTrue(yield* fs.exists(`${marker}.cleaned`));
            assert.isFalse(yield* fs.exists(child.folder));
        }),
    );

    suite.effect(
        'kills a TERM-resistant process and removes its record after the caller is interrupted',
        Effect.fnUntraced(function* () {
            const { child, fs, marker } = yield* launch(`trap ': > "$1.asked"' TERM; ${READY}; ${SERVE}`);
            const stopping = yield* Effect.forkChild(child.stop({ forceKillAfter: '1 second' }));
            yield* awaitFile(`${marker}.asked`);
            yield* Fiber.interrupt(stopping);
            yield* poll(fs.exists(child.folder), (present) => !present);
            assert.isFalse(yield* alive(child.pid));
            yield* child.stop(GRACE);
        }),
    );

    // --- [SUPERVISOR_LOSS]

    suite.effect.each([
        { identity: 'instance despite clock changes', records: ({ instance, start }: DetachedProcess) => ({ stale: { instance: `${instance}0`, start: DateTime.toEpochMillis(start) }, valid: { instance, start: 0 } }) },
        { identity: 'start time without an instance', records: ({ start }: DetachedProcess) => ({ stale: { start: 0 }, valid: { start: DateTime.toEpochMillis(start) } }) },
    ])(
        'identifies an orphaned worker by $identity',
        Effect.fnUntraced(function* ({ records }) {
            const { child, fs } = yield* orphan;
            const { pid, folder } = child;
            const receipts = records(child);
            const stale = yield* decodeReceipt({ pid, folder, ...receipts.stale });
            yield* stale.signal('SIGKILL');
            yield* stale.stop(GRACE);
            assert.isTrue(yield* alive(pid));
            assertSome(yield* DetachedProcess.read(folder), child);
            const valid = yield* decodeReceipt({ pid, folder, ...receipts.valid });
            yield* valid.stop(GRACE);
            assert.isFalse(yield* alive(pid));
            assert.isFalse(yield* fs.exists(folder));
        }),
    );

    suite.effect(
        'refuses to signal a live PID once the supervisor published its exit',
        Effect.fnUntraced(function* () {
            const { child, fs } = yield* orphan;
            const status = yield* encode({ code: 0, end: yield* Clock.currentTimeMillis });
            yield* fs.writeFileString(`${child.folder}/status`, status);
            yield* child.signal('SIGKILL');
            yield* child.stop(GRACE);
            assert.isTrue(yield* alive(child.pid));
            assert.isFalse(yield* fs.exists(child.folder));
        }),
    );
});
