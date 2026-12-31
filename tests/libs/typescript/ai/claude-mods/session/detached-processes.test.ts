import { expect, layer } from '@effect/vitest';
import { ProcessTable } from '@rasm/process/table';
import { Effect, FileSystem, Path, Schedule, Schema, Struct } from 'effect';
import { ChildProcess } from 'effect/process';
import { PluginSession } from '#/plugin-session';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { runsAfter } = PluginSession;

const decodeClaim = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Struct({ loadId: Schema.String, stale: Schema.Json }) }));
const decodePid = Schema.decodeEffect(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(1)));
const decodeStarted = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Struct({ pid: Schema.Int, ...Struct.Record(['session', 'key', 'folder', 'stdout', 'stderr', 'loadId'], Schema.String) }) }));
const decodeStored = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.JsonObject }));

const kill = Effect.fnUntraced(function* (pid: number) {
    const table = yield* ProcessTable;
    const instance = yield* Effect.fromOption(yield* table.instance(pid));
    yield* table.signal([{ pid, instance }], 'SIGKILL');
});

const readPrinted = (file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.repeat({ while: (text) => text === '', schedule: Schedule.spaced('20 millis') }), Effect.timeout('10 seconds'));
const readPid = (file: string) => Effect.flatMap(readPrinted(file), (text) => decodePid(text.trim()));

// --- [FIXTURES] ------------------------------------------------------------------------

const STUBBORN = 'trap "" TERM; echo $$; exec sleep 60';

const start = Effect.fnUntraced(function* ({ evaluate }: PluginSession['Service'], key: string, script: string, operation: 'Programs.start' | 'Programs.recover' | 'Programs.replace' | 'Programs.stopDuringPromotion' = 'Programs.start') {
    const { value } = yield* evaluate(operation, key, script).pipe(Effect.flatMap(decodeStarted));
    const entry = `detached/${value.session}/${value.key}`;
    const stored = evaluate('Engine.store.get', entry);
    return {
        ...value,
        entry,
        stored,
        running: runsAfter(value.pid),
        stop: evaluate('Programs.stop', value.key, 1),
        wait: evaluate('Programs.wait', value.key),
        rewrite: (change: (record: Schema.JsonObject) => Schema.JsonObject) =>
            stored.pipe(
                Effect.flatMap(decodeStored),
                Effect.flatMap(({ value: record }) => evaluate('Engine.store.set', entry, change(record))),
            ),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(PluginSession.layer({ plugin: 'shell-plugin' }), { buildPerTest: true, excludeTestServices: true })('detached programs of running sessions', (it) => {
    it.effect.each([
        { operation: 'Programs.stopDuringLaunch', expected: { failure: { _tag: 'Exited' } } },
        { operation: 'Programs.interruptLaunch', expected: { value: { exitCode: 0, pending: false, record: { _id: 'Option', _tag: 'None' } } } },
    ])(
        '$operation cancels the reservation before receipt publication and frees its key',
        Effect.fnUntraced(function* ({ operation, expected }) {
            const [fs, path, session] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PluginSession]);
            const launch = yield* session.evaluate(operation, 'worker');

            expect(launch).toMatchObject(expected);
            expect(yield* fs.exists(path.join(session.folder, 'started'))).toBe(false);

            const retry = yield* start(session, 'worker', 'true');
            yield* retry.stop;
        }),
    );

    it.effect(
        'keeps failed reads visible while ending the other programs',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const child = yield* start(session, 'worker', 'exec sleep 30');
            const entry = `detached/${child.session}/broken`;
            yield* session.evaluate('Engine.store.set', entry, {});
            const listed = yield* session.evaluate('DetachedProcesses.list');
            const stopped = yield* session.evaluate('DetachedProcesses.stopSession');
            yield* session.evaluate('Engine.store.delete', entry);
            const invalid = { failure: [{ subject: entry, reason: { _tag: 'InvalidReply' } }] };

            expect([listed, stopped]).toMatchObject([invalid, invalid]);
            expect(yield* child.running).toBe(false);
        }),
    );

    it.effect(
        'recovers a launch before publication and protects the next load from stale claims and cleanup',
        Effect.fnUntraced(function* () {
            const [fs, path, session] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PluginSession]);
            const child = yield* start(session, 'worker', 'echo $$; until [ -e "$HOME/resume" ]; do sleep 0.05; done; echo $$ >&2; exit 7', 'Programs.recover');
            const { value } = yield* session.evaluate('Programs.claim', child.key).pipe(Effect.flatMap(decodeClaim));
            const conflict = { _tag: 'Conflict', owner: child.entry };

            expect(value.loadId).not.toBe(child.loadId);
            expect(value.stale).toStrictEqual({ claim: conflict, kill: conflict, stop: conflict, release: conflict });
            expect(yield* session.evaluate('Programs.start', child.key, 'false')).toStrictEqual({ failure: conflict });
            expect(yield* child.stored).toMatchObject({ value: { owner: { pid: session.pid }, copy: value.loadId, pid: child.pid, folder: child.folder } });

            yield* fs.writeFileString(path.join(session.folder, 'resume'), '');

            expect(yield* child.wait).toMatchObject({ value: { code: 7 } });
            expect(yield* Effect.forEach([child.stdout, child.stderr], readPid)).toStrictEqual([child.pid, child.pid]);

            yield* child.stop;

            expect(yield* fs.exists(child.folder)).toBe(false);
        }),
    );

    it.effect(
        'stops a launch recovered by another reader after the caller was interrupted and the session began cleanup',
        Effect.fnUntraced(function* () {
            const [fs, session] = yield* Effect.all([FileSystem.FileSystem, PluginSession]);
            const child = yield* start(session, 'worker', 'exec sleep 60', 'Programs.stopDuringPromotion');

            expect(yield* child.running).toBe(false);
            expect(yield* fs.exists(child.folder)).toBe(false);
            expect(yield* child.stored).toStrictEqual({});
        }),
    );

    it.effect(
        'keeps a new launch under the same key when the old stop finishes',
        Effect.fnUntraced(function* () {
            const [fs, session] = yield* Effect.all([FileSystem.FileSystem, PluginSession]);
            const old = yield* start(session, 'worker', 'exec sleep 60');
            const child = yield* start(session, old.key, 'echo $$; exec sleep 60', 'Programs.replace');

            expect(child.folder).not.toBe(old.folder);
            expect(yield* fs.exists(old.folder)).toBe(false);
            expect(yield* old.running).toBe(false);
            expect(yield* readPid(child.stdout)).toBe(child.pid);
            expect(yield* child.running).toBe(true);

            yield* child.stop;

            expect(yield* fs.exists(child.folder)).toBe(false);
        }),
    );

    it.effect(
        'keeps the winning release or stop through failed cleanup and recovery in a live session',
        Effect.fnUntraced(function* () {
            const [fs, session] = yield* Effect.all([FileSystem.FileSystem, PluginSession]);
            const child = yield* start(session, 'worker', 'exec sleep 60');
            const done = yield* start(session, 'done', 'true');
            yield* done.wait;

            expect(yield* session.evaluate('Programs.finishWithoutSupervisor', child.key, 'stop')).toHaveProperty('failure');
            expect(yield* session.evaluate('Programs.finishWithoutSupervisor', done.key, 'release')).toHaveProperty('failure');
            expect(yield* session.evaluate('DetachedProcesses.list')).toStrictEqual({ value: [] });
            expect(yield* child.stored).toMatchObject({ value: { pid: child.pid, folder: child.folder, cleanup: { _tag: 'Stop' } } });
            expect(yield* done.stored).toMatchObject({ value: { pid: done.pid, folder: done.folder, cleanup: { _tag: 'Release' } } });
            expect(yield* child.running).toBe(true);

            yield* fs.rename(`${done.folder}/receipt`, `${done.folder}/released`);
            yield* session.evaluate('DetachedProcesses.reconcile');

            expect(yield* child.running).toBe(false);
            expect(yield* Effect.all([fs.exists(child.folder), fs.exists(done.folder)])).toStrictEqual([false, false]);
            expect(yield* Effect.all([child.stored, done.stored])).toStrictEqual([{}, {}]);
        }),
    );

    it.effect(
        'tells a killed program from one whose record of its end was lost',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const killed = yield* start(session, 'killed', 'exec sleep 30');
            const orphaned = yield* start(session, 'lost', 'echo "$PPID"; exec sleep 30');
            yield* kill(killed.pid);
            yield* kill(yield* readPid(orphaned.stdout));
            yield* kill(orphaned.pid);

            expect(yield* killed.wait).toMatchObject({ value: { code: 137 } });
            expect(yield* orphaned.wait).toStrictEqual({ value: null });
        }),
    );

    it.effect(
        'reports an interrupted wait and lets a later wait collect the same program’s exit',
        Effect.fnUntraced(function* () {
            const [fs, path, session] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PluginSession]);
            const program = yield* start(session, 'watched', 'until [ -e "$HOME/resume" ]; do sleep 0.05; done; echo $$; exit 23');

            expect(yield* session.evaluate('Programs.interruptWait', program.key)).toStrictEqual({ failure: { _tag: 'Signaled', signal: 'SIGKILL' } });
            expect(yield* program.running).toBe(true);

            yield* fs.writeFileString(path.join(session.folder, 'resume'), '');

            expect(yield* program.wait).toMatchObject({ value: { code: 23 } });
            expect(yield* readPid(program.stdout)).toBe(program.pid);

            yield* program.stop;
        }),
    );

    it.effect(
        'knows the session a program belongs to by its process, also in a record of an earlier version, and not by its id alone',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const dated = yield* start(session, 'dated', 'sleep 30');
            const reused = yield* start(session, 'reused', 'sleep 30');
            yield* dated.rewrite((record) => ({ ...record, owner: { pid: session.pid, start: 0 } }));
            yield* reused.rewrite((record) => ({ ...record, owner: { pid: session.pid, instance: 'other:1' } }));
            yield* session.evaluate('DetachedProcesses.reconcile');

            expect([yield* dated.running, yield* reused.running]).toStrictEqual([true, false]);

            yield* dated.stop;
        }),
    );

    it.effect(
        'stops a program that ignores its end signal, one with a child, one that ended and one an earlier version stored, and nothing of any is left',
        Effect.fnUntraced(function* () {
            const [fs, session] = yield* Effect.all([FileSystem.FileSystem, PluginSession]);
            const stubborn = yield* start(session, 'stubborn', STUBBORN);
            const parent = yield* start(session, 'parent', 'sleep 30 & echo $!; wait');
            const ended = yield* start(session, 'ended', 'true');
            const earlier = yield* start(session, 'earlier', 'sleep 30');
            yield* ended.wait;
            yield* earlier.rewrite((record) => Struct.omit(record, ['instance']));
            yield* readPrinted(stubborn.stdout);
            const child = yield* readPid(parent.stdout);
            yield* stubborn.stop;
            yield* session.evaluate('DetachedProcesses.stopSession');
            const programs = [stubborn, parent, ended, earlier];

            expect(yield* Effect.all([runsAfter(child), ...programs.map(Struct.get('running'))])).toStrictEqual([false, false, false, false, false]);
            expect(yield* Effect.forEach(programs, ({ folder }) => fs.exists(folder))).toStrictEqual([false, false, false, false]);
            expect(yield* session.evaluate('DetachedProcesses.list')).toStrictEqual({ value: [] });
        }),
    );

    it.effect(
        'leaves a program alone that took over the process id of one it stops',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const former = yield* start(session, 'former', 'true');
            const stranger = yield* start(session, 'stranger', 'sleep 30');
            yield* former.wait;
            yield* former.rewrite((record) => ({ ...record, pid: stranger.pid }));
            yield* former.stop;
            const runs = yield* stranger.running;
            yield* stranger.stop;

            expect([runs, yield* stranger.running]).toStrictEqual([true, false]);
        }),
    );

    it.effect(
        'starts no program for an exited owner or a refused reservation',
        Effect.fnUntraced(function* () {
            const [fs, path, session] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PluginSession]);
            const file = path.join(session.folder, 'pid');
            const script = 'echo $$ > "$HOME/pid"; exec sleep 30';
            const owner = yield* ChildProcess.make('true');
            yield* owner.exitStatus;

            expect(yield* session.evaluate('Programs.startFor', owner.pid, script)).toStrictEqual({ failure: { _tag: 'Unconfigured', missing: ['CLAUDE_PID'] } });
            expect(yield* fs.exists(file)).toBe(false);
            expect(yield* session.evaluate('Programs.startFor', session.pid, script)).toStrictEqual({ failure: { _tag: 'Denied', event: 'store.set' } });
            expect(yield* fs.exists(file)).toBe(false);
            expect(yield* session.evaluate('DetachedProcesses.find', 'denied')).toStrictEqual({ value: { _id: 'Option', _tag: 'None' } });
        }),
    );

    it.effect(
        'lists the programs of its own session alone, ends those of a session that is gone, and its own as it ends',
        Effect.fnUntraced(function* () {
            const first = yield* PluginSession;
            const orphan = yield* start(first, 'orphan', 'sleep 30');
            const second = yield* PluginSession.make({ plugin: 'shell-plugin', home: first.folder });
            const secondList = yield* second.evaluate('DetachedProcesses.list');
            const stopped = yield* start(second, 'stopped', 'sleep 30');
            const running = Effect.all([orphan.running, stopped.running]);
            yield* second.evaluate('DetachedProcesses.reconcile');
            const before = yield* running;
            yield* kill(first.pid);
            yield* first.exitStatus;
            yield* second.evaluate('DetachedProcesses.reconcile');
            const after = yield* running;
            yield* second.evaluate('DetachedProcesses.stopSession');

            expect([secondList, before, after]).toStrictEqual([{ value: [] }, [true, true], [false, true]]);
            expect([yield* running, yield* second.evaluate('DetachedProcesses.list')]).toStrictEqual([[false, false], { value: [] }]);

            const stubborn = yield* start(second, 'stubborn', STUBBORN);
            const own = [yield* start(second, 'own', 'sleep 30'), stubborn];
            yield* readPrinted(stubborn.stdout);
            const areStarted = yield* Effect.forEach(own, Struct.get('running'));
            yield* second.end;

            expect([areStarted, yield* Effect.forEach(own, ({ pid }) => runsAfter(pid, '10 seconds'))]).toStrictEqual([
                [true, true],
                [false, false],
            ]);
        }),
    );
});
