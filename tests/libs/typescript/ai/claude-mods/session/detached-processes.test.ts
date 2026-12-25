import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { Effect, FileSystem, Layer, Number, Option, Path, Schema } from 'effect';
import { HeadlessSession } from '#/headless-session';

// --- [FIXTURES] ------------------------------------------------------------------------

const when: unknown = expect.any(String);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStarted = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.StructWithRest(Schema.Struct({ pid: Schema.Int, supervisor: Schema.Int, folder: Schema.String }), [Schema.Record(Schema.String, Schema.Json)]) }));
const isRunning = (pid: number) => ProcessTree.read.pipe(Effect.map((tree) => Option.isSome(tree.get(pid))));
const kill = (...targets: readonly string[]) => runProcess(['kill', '-s', 'KILL', '--', ...targets]);
const start = ({ evaluate }: HeadlessSession['Service'], key: string, script: string, operation = 'DetachedProcesses.start') =>
    evaluate(operation, key, script).pipe(
        Effect.flatMap(decodeStarted),
        Effect.map(({ value }) => value),
    );
const session = HeadlessSession.make({ plugin: 'sample-plugin' });

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provideMerge(ProcessTable.layer, nodeServices), { excludeTestServices: true })('detached programs of running sessions', (it) => {
    it.effect(
        'keeps a program of the running Claude Code process past the event that started it, held by key for the copy that claims it',
        Effect.fnUntraced(function* () {
            const [fs, path, host] = yield* Effect.all([FileSystem.FileSystem, Path.Path, session]);
            const child = yield* start(host, 'worker', 'echo blue; exit 7');

            expect(child).toMatchObject({ key: 'worker', owner: { pid: host.pid } });
            expect(yield* host.evaluate('DetachedProcesses.find', 'worker')).toStrictEqual({ value: { _id: 'Option', _tag: 'Some', value: child } });
            expect(yield* host.evaluate('DetachedProcesses.claim', 'worker')).toStrictEqual({ value: true });
            expect(yield* host.evaluate('DetachedProcesses.wait', 'worker')).toStrictEqual({ value: { _tag: 'Exited', code: 7, end: when } });
            expect(yield* fs.readFileString(path.join(child.folder, 'stdout'))).toBe('blue\n');
        }),
    );

    it.effect(
        'tells a killed program from one whose record of its end was lost',
        Effect.fnUntraced(function* () {
            const host = yield* session;
            const killed = yield* start(host, 'killed', 'sleep 30');
            const lost = yield* start(host, 'lost', 'sleep 30');
            yield* kill(`-${killed.pid}`);
            yield* kill(`${lost.supervisor}`, `-${lost.pid}`);

            expect([yield* host.evaluate('DetachedProcesses.wait', 'killed'), yield* host.evaluate('DetachedProcesses.wait', 'lost')]).toStrictEqual([{ value: { _tag: 'Exited', code: 137, end: when } }, { value: { _tag: 'Lost' } }]);
        }),
    );

    it.effect(
        'lists and stops the programs of its own session alone, and ends those of a session that is gone',
        Effect.fnUntraced(function* () {
            const first = yield* session;
            const orphan = yield* start(first, 'orphan', 'sleep 30');
            const second = yield* HeadlessSession.make({ plugin: 'sample-plugin', home: first.folder });
            const listed = yield* second.evaluate('DetachedProcesses.list');
            const own = yield* start(second, 'own', 'sleep 30');
            const running = Effect.all({ orphan: isRunning(orphan.pid), own: isRunning(own.pid) });
            yield* second.evaluate('DetachedProcesses.reconcile');

            expect([listed, yield* running]).toStrictEqual([{ value: [] }, { orphan: true, own: true }]);

            yield* kill(`${first.pid}`);
            yield* first.exitStatus;
            yield* second.evaluate('DetachedProcesses.reconcile');

            expect(yield* running).toStrictEqual({ orphan: false, own: true });

            yield* second.evaluate('DetachedProcesses.stopSession');

            expect([yield* running, yield* second.evaluate('DetachedProcesses.list')]).toStrictEqual([{ orphan: false, own: false }, { value: [] }]);
        }),
    );

    it.effect(
        'ends the programs of a supervised session as it ends',
        Effect.fnUntraced(function* () {
            const host = yield* HeadlessSession.make({ plugin: 'shell-plugin' });
            const { pid } = yield* start(host, 'worker', 'sleep 30', 'Supervised.start');
            const before = yield* isRunning(pid);
            yield* host.end;
            yield* host.exitStatus;

            expect([before, yield* isRunning(pid)]).toStrictEqual([true, false]);
        }),
    );

    it.effect(
        'ends a program it could not record, and starts none for a process that is not running',
        Effect.fnUntraced(function* () {
            const [fs, path, host] = yield* Effect.all([FileSystem.FileSystem, Path.Path, session]);
            const file = path.join(host.folder, 'pid');
            const script = `echo $$ > ${file}; exec sleep 30`;

            expect(yield* host.evaluate('DetachedProcesses.startFor', 4_194_303, script)).toStrictEqual({ failure: { _tag: 'Unconfigured', missing: ['CLAUDE_PID'] } });
            expect(yield* fs.exists(file)).toBe(false);
            expect(yield* host.evaluate('DetachedProcesses.startFor', host.pid, script)).toStrictEqual({ failure: { _tag: 'Refused', event: 'store.set' } });

            const pid = Option.getOrThrow(Number.parse(yield* fs.readFileString(file)));

            expect(yield* isRunning(pid)).toBe(false);
        }),
    );
});
