import { expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { Array, Effect, Fiber, FileSystem, Number, Option, Path, Record, Schedule, Schema, Struct } from 'effect';
import { PluginSession } from '#/plugin-session';

// --- [FIXTURES] ------------------------------------------------------------------------

const when: unknown = expect.any(String);
const STUBBORN = 'trap "" TERM; echo ready; while :; do sleep 0.05; done';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { runsAfter } = PluginSession;
const decodeStarted = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.StructWithRest(Schema.Struct({ session: Schema.String, key: Schema.String, pid: Schema.Int, folder: Schema.String, stdout: Schema.String, stderr: Schema.String }), [Schema.Record(Schema.String, Schema.Json)]) }));
const decodeStored = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Record(Schema.String, Schema.Json) }));
const kill = (...targets: readonly string[]) => runProcess(['kill', '-s', 'KILL', '--', ...targets]);
const findProcess = (pid: number) =>
    ProcessTable.use(({ processes }) => processes).pipe(
        Effect.flatMap((processes) => Effect.fromOption(Array.findFirst(processes, (process) => process.pid === pid))),
        Effect.provide(ProcessTable.layer),
    );
const readPrinted = (file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.repeat({ while: (text) => text === '', schedule: Schedule.spaced('20 millis') }), Effect.timeout('10 seconds'));
const start = Effect.fnUntraced(function* ({ evaluate }: PluginSession['Service'], key: string, script: string) {
    const { value } = yield* evaluate('Programs.start', key, script).pipe(Effect.flatMap(decodeStarted));
    return value;
});
const rewrite = Effect.fnUntraced(function* ({ evaluate }: PluginSession['Service'], { key, session }: { readonly key: string; readonly session: string }, change: (record: Record.ReadonlyRecord<string, Schema.Json>) => Record.ReadonlyRecord<string, Schema.Json>) {
    const entry = `detached/${session}/${key}`;
    const { value } = yield* evaluate('Engine.store.get', entry).pipe(Effect.flatMap(decodeStored));
    yield* evaluate('Engine.store.set', entry, change(value));
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(PluginSession.layer({ plugin: 'shell-plugin' }), { excludeTestServices: true })('detached programs of running sessions', (it) => {
    it.effect(
        'keeps a program of the running Claude Code process past the event that started it, held by key for the copy that claims it from an earlier one',
        Effect.fnUntraced(function* () {
            const [fs, session] = yield* Effect.all([FileSystem.FileSystem, PluginSession]);
            const child = yield* start(session, 'worker', 'echo blue; echo red >&2; exit 7');
            yield* rewrite(session, child, (record) => ({ ...record, copy: 'earlier' }));

            expect(child).toMatchObject({ key: 'worker', owner: { pid: session.pid } });
            expect(yield* session.evaluate('DetachedProcesses.find', 'worker')).toStrictEqual({ value: { _id: 'Option', _tag: 'Some', value: { ...Struct.omit(child, ['stdout', 'stderr']), loadId: 'earlier' } } });
            expect(yield* session.evaluate('Programs.claim', 'worker')).toStrictEqual({ value: true });
            expect(yield* session.evaluate('Programs.wait', 'worker')).toStrictEqual({ value: { _tag: 'Exited', code: 7, end: when } });
            expect([yield* fs.readFileString(child.stdout), yield* fs.readFileString(child.stderr)]).toStrictEqual(['blue\n', 'red\n']);
        }),
    );

    it.effect(
        'tells a killed program from one whose record of its end was lost',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const killed = yield* start(session, 'killed', 'sleep 30');
            const orphaned = yield* start(session, 'lost', 'sleep 30');
            yield* kill(`-${killed.pid}`);
            const { parentPid } = yield* findProcess(orphaned.pid);
            yield* kill(`${parentPid}`, `-${orphaned.pid}`);

            expect([yield* session.evaluate('Programs.wait', 'killed'), yield* session.evaluate('Programs.wait', 'lost')]).toStrictEqual([{ value: { _tag: 'Exited', code: 137, end: when } }, { value: { _tag: 'Lost' } }]);
        }),
    );

    it.effect(
        'fails a wait that is cut short, as its program runs on',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const program = yield* start(session, 'watched', 'sleep 30');
            const waiting = yield* Effect.forkChild(session.evaluate('Programs.wait', 'watched'));
            yield* runProcess(['bash', '-c', 'until pkill -x cat -P "$(pgrep -d, -f -- "$1")"; do sleep 0.05; done', 'bash', program.folder], { timeout: '10 seconds' });

            expect(yield* Fiber.join(waiting)).toStrictEqual({ failure: { _tag: 'Exited', code: 143 } });
            expect(yield* runsAfter(program.pid, 0)).toBe(true);

            yield* session.evaluate('Programs.stop', 'watched', 1);
        }),
    );

    it.effect(
        'knows the session a program belongs to by its process, also in a record of an earlier version, and not by its id alone',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession;
            const dated = yield* start(session, 'dated', 'sleep 30');
            const reused = yield* start(session, 'reused', 'sleep 30');
            yield* rewrite(session, dated, (record) => ({ ...record, owner: { pid: session.pid, start: 0 } }));
            yield* rewrite(session, reused, (record) => ({ ...record, owner: { pid: session.pid, instance: 'other:1' } }));
            yield* session.evaluate('DetachedProcesses.reconcile');

            expect([yield* runsAfter(dated.pid, 0), yield* runsAfter(reused.pid, 0)]).toStrictEqual([true, false]);

            yield* session.evaluate('Programs.stop', 'dated', 1);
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
            yield* session.evaluate('Programs.wait', 'ended');
            yield* rewrite(session, earlier, Record.remove('instance'));
            yield* readPrinted(stubborn.stdout);
            const child = Option.getOrThrow(Number.parse(yield* readPrinted(parent.stdout)));
            yield* session.evaluate('Programs.stop', 'stubborn', 1);
            yield* session.evaluate('DetachedProcesses.stopSession');
            const programs = [stubborn, parent, ended, earlier];

            expect(yield* Effect.forEach([child, ...programs.map(Struct.get('pid'))], (pid) => runsAfter(pid, 0))).toStrictEqual([false, false, false, false, false]);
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
            yield* session.evaluate('Programs.wait', 'former');
            yield* rewrite(session, former, (record) => ({ ...record, pid: stranger.pid }));
            yield* session.evaluate('Programs.stop', 'former', 1);
            const runs = yield* runsAfter(stranger.pid, 0);
            yield* session.evaluate('Programs.stop', 'stranger', 1);

            expect([runs, yield* runsAfter(stranger.pid, 0)]).toStrictEqual([true, false]);
        }),
    );

    it.effect(
        'ends a program it could not record, and starts none for a process that is not running',
        Effect.fnUntraced(function* () {
            const [fs, path, session] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PluginSession]);
            const file = path.join(session.folder, 'pid');
            const script = `echo $$ > ${file}; exec sleep 30`;

            expect(yield* session.evaluate('Programs.startFor', 4_194_303, script)).toStrictEqual({ failure: { _tag: 'Unconfigured', missing: ['CLAUDE_PID'] } });
            expect(yield* fs.exists(file)).toBe(false);
            expect(yield* session.evaluate('Programs.startFor', session.pid, script)).toStrictEqual({ failure: { _tag: 'Denied', event: 'store.set' } });

            const pid = Option.getOrThrow(Number.parse(yield* fs.readFileString(file)));

            expect(yield* runsAfter(pid, '10 seconds')).toBe(false);
        }),
    );

    it.effect(
        'lists the programs of its own session alone, ends those of a session that is gone, and its own as it ends',
        Effect.fnUntraced(function* () {
            const first = yield* PluginSession.make({ plugin: 'shell-plugin' });
            const orphan = yield* start(first, 'orphan', 'sleep 30');
            const second = yield* PluginSession.make({ plugin: 'shell-plugin', home: first.folder });
            const secondList = yield* second.evaluate('DetachedProcesses.list');
            const stopped = yield* start(second, 'stopped', 'sleep 30');
            const running = Effect.forEach([orphan, stopped], ({ pid }) => runsAfter(pid, 0));
            yield* second.evaluate('DetachedProcesses.reconcile');
            const before = yield* running;
            yield* kill(`${first.pid}`);
            yield* first.exitStatus;
            yield* second.evaluate('DetachedProcesses.reconcile');
            const after = yield* running;
            yield* second.evaluate('DetachedProcesses.stopSession');

            expect([secondList, before, after]).toStrictEqual([{ value: [] }, [true, true], [false, true]]);
            expect([yield* running, yield* second.evaluate('DetachedProcesses.list')]).toStrictEqual([[false, false], { value: [] }]);

            const stubborn = yield* start(second, 'stubborn', STUBBORN);
            const own = [yield* start(second, 'own', 'sleep 30'), stubborn];
            yield* readPrinted(stubborn.stdout);
            const areStarted = yield* Effect.forEach(own, ({ pid }) => runsAfter(pid, 0));
            yield* second.end;
            yield* second.exitStatus;

            expect([areStarted, yield* Effect.forEach(own, ({ pid }) => runsAfter(pid, '10 seconds'))]).toStrictEqual([
                [true, true],
                [false, false],
            ]);
        }),
    );
});
