import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { DetachedProcess } from '@rasm/process/detached';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { DateTime, Effect, FileSystem, Layer, Option, Schedule, Schema, Struct } from 'effect';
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
        Effect.tap(({ parent }) => Effect.sync(() => process.kill(parent, 'SIGKILL'))),
        Effect.andThen(child.wait()),
    );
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

    it.effect.skipIf(process.platform !== 'linux')(
        'stops a program whose supervisor is gone after the clock was set, where `ps` states another start than before',
        Effect.fnUntraced(function* () {
            const [fs, spawner] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
            const bin = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(`${bin}/ps`, '#!/bin/sh\necho "Thu Jan  1 00:00:00 1970"\n', { mode: 0o755 });
            const { child, left } = yield* start(`${READY}; sleep 30`);
            yield* endSupervisor(child);
            const moved = ChildProcessSpawner.make((command) => spawner.spawn(ChildProcess.setEnv(command, { PATH: `${bin}:${process.env['PATH']}` })));
            yield* Effect.provideService(child.stop(GRACE), ChildProcessSpawner.ChildProcessSpawner, moved);
            assert.deepStrictEqual(yield* left, []);
        }),
    );

    it.effect.each([
        { name: 'its own record', former: { instance: 'another-boot:1' } },
        { name: 'a record of an earlier version', former: { instance: undefined, start: DateTime.makeUnsafe(0) } },
    ])(
        'signals no process that took over the PID of a program whose supervisor is gone, by $name',
        Effect.fnUntraced(function* ({ former }) {
            const { child, left } = yield* start(`${READY}; sleep 30`);
            yield* endSupervisor(child);
            assert.deepStrictEqual(yield* child.wait(), Option.none());
            const stored = yield* encodeJson({ ...child, start: DateTime.toEpochMillis(former.start ?? child.start), instance: former.instance });
            const taken = yield* decodeRecord(stored);
            yield* taken.signal('SIGKILL');
            yield* taken.stop(GRACE);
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
