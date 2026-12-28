import { convertProcessSignalToExitCode } from 'node:util';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { DetachedProcess } from '@rasm/process/detached';
import { runProcess } from '@rasm/process/run';
import { DateTime, Duration, Effect, Exit, Fiber, FileSystem, Redacted, Schedule, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { Assert } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const GRACE = { forceKillAfter: '300 millis' } as const;
const SERVE = String.raw`setTimeout(() => {}, 30000); process.stdout.write(process.pid + "\n")`;
const TERM = 'process.on("SIGTERM", () => require("node:fs").appendFileSync("asked", "T"))';
const encode = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const processId = Schema.decodeUnknownSync(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(1)));
const temporary = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* fs.makeTempDirectoryScoped().pipe(Effect.flatMap(fs.realPath));
    return { fs, root };
});

// --- [OBSERVATION]

const observe = (pid: number) => runProcess(['ps', '-p', String(pid), '-o', 'ppid=,stat='], { accepts: (result) => result.hasExitCode(0, 1) }).pipe(Effect.map(({ text }) => text.trim().split(/\s+/v)));
const alive = (pid: number) => Effect.map(observe(pid), ([, status]) => status !== undefined && !status.startsWith('Z'));
const poll = <A, E, R>(sample: Effect.Effect<A, E, R>, until: (value: A) => boolean) => sample.pipe(Effect.repeat({ until, schedule: Schedule.spaced('20 millis') }), Effect.timeout('10 seconds'));
const exit = (child: DetachedProcess) => child.wait().pipe(Effect.timeout('5 seconds'), Effect.flatMap(Effect.fromOption));

// --- [LIFETIME]

const spawn = (...args: Parameters<typeof DetachedProcess.start>) => Effect.acquireRelease(DetachedProcess.start(...args), (child, outcome) => (Exit.isSuccess(outcome) ? Effect.void : Effect.orDie(child.stop({ forceKillAfter: Duration.zero }))));

const launch = Effect.fnUntraced(function* (script: string, ...args: readonly string[]) {
    const { fs, root } = yield* temporary;
    const command = ChildProcess.make(process.execPath, ['-e', script, ...args], { cwd: root });
    const child = yield* spawn(command, `${root}/two words`);
    const line = yield* poll(fs.readFileString(child.stdout), (text) => text.endsWith('\n'));
    return { child, fs, root, member: processId(line.trim()) };
});

const group = launch('require("node:child_process").spawn(process.execPath, ["-e", process.argv[1]], { stdio: "inherit" })', `${TERM}; ${SERVE}`);

const loseSupervisor = Effect.fnUntraced(function* (child: DetachedProcess) {
    const [parent] = yield* observe(child.pid);
    yield* Effect.sync(() => process.kill(processId(parent), 'SIGKILL'));
    assertNone(yield* child.wait().pipe(Effect.timeout('5 seconds')));
    assert.isTrue(yield* alive(child.pid));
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
            yield* DetachedProcess.reserve(folder);
            const failure = yield* Effect.flip(spawn(ChildProcess.make(`${root}/missing`), { reserved: folder }));
            Assert.hasTag(failure, 'ProcessError');
            Assert.hasTag(failure.reason, 'Exited');
            assert.isFalse(yield* DetachedProcess.pending(folder));
            const child = yield* spawn(ChildProcess.make(process.execPath, ['-e', 'process.exitCode = 127']), folder);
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
            const child = yield* spawn(ChildProcess.make(process.execPath, args, options), `${root}/job`);
            assert.strictEqual((yield* exit(child)).code, 0);
            assert.strictEqual(yield* fs.readFileString(child.stdout), `${yield* encode([['', 'a b', '$HOME\n*'], 'sent', path, null])}\n`);
        }),
    );

    suite.effect(
        'preserves shell operands from $1 and captures both logs relative to the working directory',
        Effect.fnUntraced(function* () {
            const { fs, root } = yield* temporary;
            const command = ChildProcess.make('printf "%s|" "$0" "$@"; pwd >&2', ['a b', '$(pwd)', ''], { cwd: root, shell: '/bin/sh', stdout: 'ignore', stderr: 'ignore' });
            const child = yield* spawn(command, 'two words');
            assert.strictEqual(child.folder, `${root}/two words`);
            assert.strictEqual((yield* exit(child)).code, 0);
            assert.deepStrictEqual([yield* fs.readFileString(child.stdout), yield* fs.readFileString(child.stderr)], ['/bin/sh|a b|$(pwd)||', `${root}\n`]);
        }),
    );

    // --- [RECEIPTS]

    suite.effect(
        'rejects a second launch until release and protects its receipt once it owns the folder',
        Effect.fnUntraced(function* () {
            const { child, fs } = yield* launch(SERVE);
            const start = spawn(ChildProcess.make(process.execPath, ['-p', '"second"']), { reserved: child.folder });
            const failure = yield* Effect.flip(start);
            Assert.hasTag(failure, 'ProcessError');
            Assert.hasTag(failure.reason, 'Exited');
            yield* child.signal('SIGKILL');
            assert.strictEqual((yield* exit(child)).code, convertProcessSignalToExitCode('SIGKILL'));
            assert.strictEqual(yield* fs.readFileString(child.stdout), `${child.pid}\n`);
            yield* child.release();
            assertNone(yield* DetachedProcess.read(child.folder));
            yield* DetachedProcess.reserve(child.folder);
            assert.isTrue(yield* DetachedProcess.cancel(child.folder));
            yield* Effect.flip(start);
            assert.isFalse(yield* DetachedProcess.pending(child.folder));
            yield* DetachedProcess.reserve(child.folder);
            const replacement = yield* start;
            assert.isFalse(yield* DetachedProcess.cancel(child.folder));
            assertNone(yield* child.wait());
            yield* child.stop(GRACE);
            yield* child.release();
            assertSome(yield* DetachedProcess.read(child.folder), replacement);
            assert.strictEqual((yield* exit(replacement)).code, 0);
            assert.strictEqual(yield* fs.readFileString(replacement.stdout), 'second\n');
        }),
    );

    suite.effect(
        'keeps a second waiter across interruption, pause and resume after reattachment',
        Effect.fnUntraced(function* () {
            const { child, fs } = yield* launch(`process.on("SIGUSR2", () => { console.log("out"); console.error("err"); process.exit(7) }); ${SERVE}`);
            const attached = yield* DetachedProcess.read(child.folder).pipe(Effect.flatMap(Effect.fromOption));
            const cancelled = yield* Effect.forkChild(child.wait());
            const waiting = yield* Effect.forkChild(attached.wait());
            yield* attached.signal('SIGSTOP');
            yield* poll(observe(child.pid), ([, status]) => status?.startsWith('T') === true);
            yield* Fiber.interrupt(cancelled);
            Assert.hasInterruptsOnly(yield* Fiber.await(cancelled));
            yield* attached.signal('SIGCONT');
            yield* attached.signal('SIGUSR2');
            const result = yield* Fiber.join(waiting).pipe(Effect.timeout('5 seconds'), Effect.flatMap(Effect.fromOption));
            assert.strictEqual(result.code, 7);
            assert.isTrue(DateTime.between(result.end, { minimum: attached.start, maximum: yield* DateTime.now }));
            assertSome(yield* attached.wait(), result);
            assert.deepStrictEqual([yield* fs.readFileString(attached.stdout), yield* fs.readFileString(attached.stderr)], [`${child.pid}\nout\n`, 'err\n']);
        }),
    );

    // --- [SHUTDOWN]

    suite.effect(
        'passes a stop command to another runner and removes the surviving child of an exited leader',
        Effect.fnUntraced(function* () {
            const { child, fs, member } = yield* group;
            yield* Effect.sync(() => process.kill(child.pid, 'SIGKILL'));
            assert.strictEqual((yield* exit(child)).code, convertProcessSignalToExitCode('SIGKILL'));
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
            const { child, fs, root } = yield* launch(`${TERM}; process.on("SIGUSR2", () => { require("node:fs").writeFileSync("cleaned", ""); process.exit() }); ${SERVE}`);
            const stopping = yield* Effect.all([child.release(), child.stop({ forceKillAfter: 'Infinity' })], { concurrency: 'unbounded' }).pipe(Effect.forkChild);
            yield* poll(fs.exists(`${root}/asked`), Boolean);
            assertSome(yield* DetachedProcess.read(child.folder), child);
            yield* child.signal('SIGUSR2');
            yield* Fiber.join(stopping).pipe(Effect.timeout('5 seconds'));
            assert.strictEqual(yield* fs.readFileString(`${root}/asked`), 'T');
            assert.isTrue(yield* fs.exists(`${root}/cleaned`));
            assert.isFalse(yield* fs.exists(child.folder));
        }),
    );

    suite.effect(
        'kills a TERM-resistant process and removes its record after the caller is interrupted',
        Effect.fnUntraced(function* () {
            const { child, fs, root } = yield* launch(`${TERM}; ${SERVE}`);
            const stopping = yield* Effect.forkChild(child.stop({ forceKillAfter: '1 second' }));
            yield* poll(fs.exists(`${root}/asked`), Boolean);
            yield* Fiber.interrupt(stopping);
            Assert.hasInterruptsOnly(yield* Fiber.await(stopping));
            yield* poll(fs.exists(child.folder), (present) => !present);
            assert.isFalse(yield* alive(child.pid));
            yield* child.stop(GRACE);
        }),
    );

    // --- [SUPERVISOR_LOSS]

    suite.effect.each([
        { identity: 'instance despite clock changes', records: (child: DetachedProcess) => ({ stale: { ...child, instance: `${child.instance}0` }, valid: { ...child, start: DateTime.makeUnsafe(0) } }) },
        { identity: 'start time without an instance', records: ({ pid, folder, start }: DetachedProcess) => ({ stale: { pid, folder, start: DateTime.makeUnsafe(0) }, valid: { pid, folder, start } }) },
    ])(
        'identifies an orphaned worker by $identity',
        Effect.fnUntraced(function* ({ records }) {
            const { child, fs } = yield* launch(SERVE);
            yield* loseSupervisor(child);
            const { pid, folder } = child;
            const receipts = records(child);
            const stale = DetachedProcess.make(receipts.stale);
            yield* stale.signal('SIGKILL');
            yield* stale.stop(GRACE);
            assert.isTrue(yield* alive(pid));
            assertSome(yield* DetachedProcess.read(folder), child);
            yield* DetachedProcess.make(receipts.valid).stop(GRACE);
            assert.isFalse(yield* alive(pid));
            assert.isFalse(yield* fs.exists(folder));
        }),
    );

    suite.effect.each([
        {
            phase: 'before',
            expected: 'TT',
            signal: (child: DetachedProcess) =>
                Effect.andThen(
                    child.signal('SIGTERM'),
                    poll(alive(child.pid), (running) => !running),
                ),
        },
        { phase: 'during', expected: 'T', signal: () => Effect.void },
    ])(
        'stops a resistant member when the leader exits $phase recovery from supervisor loss',
        Effect.fnUntraced(function* ({ signal, expected }) {
            const { child, fs, member, root } = yield* group;
            yield* loseSupervisor(child);
            assert.strictEqual(processId((yield* observe(member))[0]), child.pid);
            yield* signal(child);
            yield* child.stop(GRACE).pipe(Effect.timeout('5 seconds'));
            assert.strictEqual(yield* fs.readFileString(`${root}/asked`), expected);
            assert.isFalse(yield* alive(child.pid));
            assert.isFalse(yield* alive(member));
            assert.isFalse(yield* fs.exists(child.folder));
        }),
    );
});
