import { execFileSync } from 'node:child_process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { DetachedProcess } from '@rasm/process/detached';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { DateTime, Effect, Fiber, FileSystem, Layer, Option, Schedule, Schema, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeRecord = Schema.encodeEffect(Schema.fromJsonString(DetachedProcess));
const encodeJson = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const decodeRecord = Schema.decodeEffect(Schema.fromJsonString(DetachedProcess));

// --- [FIXTURES] ------------------------------------------------------------------------

const GRACE = { forceKillAfter: '300 millis' } as const;

const makeFolder = Effect.map(
    FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()),
    (parent) => `${parent}/two words/held`,
);
const start = Effect.fnUntraced(function* (script: string) {
    const [fs, folder] = yield* Effect.all([FileSystem.FileSystem, makeFolder]);
    const started = yield* Effect.acquireRelease(DetachedProcess.start(ChildProcess.make('/bin/sh', ['-c', script, 'sh', `${folder}.ready`]), folder), (child) => Effect.ignore(child.signal('SIGKILL')));
    yield* fs.exists(`${folder}.ready`).pipe(Effect.repeat({ until: Boolean, schedule: Schedule.spaced('20 millis') }));
    const child = yield* Effect.flatMap(encodeRecord(started), decodeRecord);
    const members = yield* Effect.map(ProcessTree.read, (tree) => Option.match(tree.subtree(child.pid), { onNone: () => [], onSome: Struct.get('processes') }));
    const left = Effect.map(ProcessTree.read, (tree) => members.filter(({ pid }) => Option.isSome(tree.get(pid))).map(Struct.get('pid')));
    return { child, folder, members, left };
});
const endSupervisor = (child: DetachedProcess) =>
    ProcessTree.read.pipe(
        Effect.flatMap((tree) => Effect.fromOption(tree.get(child.pid))),
        Effect.tap(({ parentPid }) => Effect.sync(() => process.kill(parentPid, 'SIGKILL'))),
        Effect.andThen(child.wait()),
    );
const searching = <A, E, R>(PATH: string, effect: Effect.Effect<A, E, R>) => Effect.updateService(effect, ChildProcessSpawner.ChildProcessSpawner, (spawner) => ChildProcessSpawner.make((command) => spawner.spawn(ChildProcess.setEnv(command, { PATH }))));
const READY = 'echo > "$1"';

// --- [TESTS] ---------------------------------------------------------------------------

suite(Layer.provideMerge(ProcessTable.layer, layer), { excludeTestServices: true })('DetachedProcess', (it) => {
    it.effect(
        'runs a program on after its starter let go, and tells whoever holds its record what it printed, how it ended and when, however often it is asked',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { child, members } = yield* start(`${READY}; sleep 0.5; echo out; echo err >&2; exit 7`);
            assert.deepStrictEqual(members.filter(({ pid }) => pid === child.pid).map(Struct.get('started')), [child.start]);
            const ended = yield* child.wait();
            const after = yield* DateTime.now;
            yield* Effect.sleep('50 millis');
            assert.deepStrictEqual(yield* child.wait(), ended);
            assert.deepStrictEqual(Option.map(ended, Struct.get('code')), Option.some(7));
            assert.isTrue(Option.exists(ended, ({ end }) => DateTime.between(end, { minimum: child.start, maximum: after })));
            assert.deepStrictEqual([yield* fs.readFileString(child.stdout), yield* fs.readFileString(child.stderr)], ['out\n', 'err\n']);
        }),
    );

    it.effect.each([
        { name: 'a program that ends at the signal', script: `${READY}; sleep 30`, before: () => Effect.void },
        { name: 'a program that ignores the signal, with one it started', script: `trap "" TERM; sleep 30 & ${READY}; while :; do sleep 0.05; done`, before: () => Effect.void },
        {
            name: 'a program that ended by itself, with one it left behind that ignores the signal',
            script: `trap "" TERM; sleep 30 & ${READY}; while [ ! -e "$1.go" ]; do sleep 0.05; done`,
            before: (child: DetachedProcess) =>
                Effect.andThen(
                    FileSystem.FileSystem.use((fs) => fs.writeFileString(`${child.folder}.ready.go`, '')),
                    child.wait(),
                ),
        },
        { name: 'a program that ended by itself', script: READY, before: (child: DetachedProcess) => child.wait() },
        { name: 'a program whose supervisor is gone', script: `${READY}; sleep 30`, before: endSupervisor },
        { name: 'a program that was stopped before', script: `${READY}; sleep 30`, before: (child: DetachedProcess) => child.stop(GRACE) },
    ])(
        'leaves neither a process nor a folder of $name',
        Effect.fnUntraced(function* ({ script, before }) {
            const { child, folder, left } = yield* start(script);
            yield* before(child);
            yield* child.stop(GRACE);
            assert.deepStrictEqual(yield* left, []);
            assert.isFalse(yield* FileSystem.FileSystem.use((fs) => fs.exists(folder)));
        }),
    );

    it.effect(
        'gives a program its grace to clean up, and no longer than it needs',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { child, folder } = yield* start(`trap 'sleep 0.2; echo > "$1.cleaned"; exit' TERM; ${READY}; while :; do sleep 0.05; done`);
            yield* Effect.timeout(child.stop({ forceKillAfter: 'Infinity' }), '10 seconds');
            assert.isTrue(yield* fs.exists(`${folder}.ready.cleaned`));
        }),
    );

    it.effect(
        'finishes a stop whose caller is cut while the program still has its grace',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const until = (path: string, isThere: boolean) => fs.exists(path).pipe(Effect.repeat({ until: (exists) => exists === isThere, schedule: Schedule.spaced('20 millis') }), Effect.timeout('10 seconds'));
            const { child, folder, left } = yield* start(`trap 'echo > "$1.asked"' TERM; ${READY}; while :; do sleep 0.05; done`);
            const stopping = yield* Effect.forkChild(child.stop({ forceKillAfter: '1 second' }));
            yield* until(`${folder}.ready.asked`, true);
            yield* Fiber.interrupt(stopping);
            yield* until(folder, false);
            assert.deepStrictEqual(yield* left, []);
        }),
    );

    it.effect(
        'states the command that stops a program, for a host that runs commands its own way',
        Effect.fnUntraced(function* () {
            const { child, folder, left } = yield* start(`trap "" TERM; ${READY}; while :; do sleep 0.05; done`);
            const [program, ...args] = child.stopArgv(GRACE);
            yield* Effect.sync(() => execFileSync(program, args));
            assert.deepStrictEqual(yield* left, []);
            assert.isFalse(yield* FileSystem.FileSystem.use((fs) => fs.exists(folder)));
        }),
    );

    it.effect.each(process.platform === 'linux' ? ['/proc'] : [])(
        'stops a program whose supervisor is gone after the clock was set, where `ps` states another start than before',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const bin = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(`${bin}/ps`, '#!/bin/sh\necho "Thu Jan  1 00:00:00 1970"\n', { mode: 0o755 });
            const { child, left } = yield* start(`${READY}; sleep 30`);
            yield* endSupervisor(child);
            yield* searching(`${bin}:${process.env['PATH']}`, child.stop(GRACE));
            assert.deepStrictEqual(yield* left, []);
        }),
    );

    it.effect.each([
        { name: 'its own record', former: ({ instance, start: startTime }: DetachedProcess) => ({ instance: `${instance}0`, start: DateTime.subtract(startTime, { minutes: 1 }) }) },
        { name: 'its exit status', former: ({ instance }: DetachedProcess) => ({ instance }), status: '0\n' },
        { name: 'a record of an earlier version', former: () => ({ instance: undefined, start: DateTime.makeUnsafe(0) }) },
    ])(
        'signals no process that took over the PID of a program whose supervisor is gone, by $name, with `ps` or without',
        Effect.fnUntraced(function* ({ former, status }) {
            const fs = yield* FileSystem.FileSystem;
            const { child, left } = yield* start(`${READY}; sleep 30`);
            yield* endSupervisor(child);
            assert.deepStrictEqual(yield* child.wait(), Option.none());
            yield* status === undefined ? Effect.void : fs.writeFileString(`${child.folder}/status`, status);
            const record = { ...child, ...former(child) };
            const stale = yield* Effect.flatMap(encodeJson({ ...record, start: DateTime.toEpochMillis(record.start) }), decodeRecord);
            const bin = yield* fs.makeTempDirectoryScoped();
            yield* Effect.forEach(['bash', 'cat', 'grep', 'rm', 'sleep'], (name) => Effect.flatMap(runProcess(['/bin/sh', '-c', 'command -v "$1"', 'sh', name]), ({ text }) => fs.symlink(text, `${bin}/${name}`)));
            yield* stale.signal('SIGKILL');
            yield* searching(bin, Effect.andThen(stale.signal('SIGKILL'), stale.stop(GRACE)));
            const alive = yield* left;
            yield* Effect.sync(() => process.kill(-child.pid, 'SIGKILL'));
            assert.include(alive, child.pid);
        }),
    );

    it.effect(
        'stops a program by the record an earlier version stored',
        Effect.fnUntraced(function* () {
            const { child, folder, left } = yield* start(`${READY}; sleep 30`);
            const stored = yield* encodeJson({ key: 'worker', pid: child.pid, supervisor: 1, start: DateTime.toEpochMillis(child.start) - 2345, folder });
            yield* Effect.flatMap(decodeRecord(stored), (old) => old.stop(GRACE));
            assert.deepStrictEqual(yield* left, []);
        }),
    );
});
