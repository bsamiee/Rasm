import { ModError } from '@rasm/claude-mods/errors';
import { DetachedProcesses } from '@rasm/claude-mods/session/detached-processes';
import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { runProcess } from '@rasm/process/run';
import { Clock, Config, ConfigProvider, Context, Effect, FileSystem, Iterable, Layer, Number, Ref, Stream, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spawn = (command: ChildProcess.Command) => ChildProcessSpawner.ChildProcessSpawner.use((spawner) => spawner.spawn(command));
const build = (key: string, script: string) => ({ key, name: 'build', command: ChildProcess.make('bash', ['-c', script]) });

const system = {
    DetachedProcesses: DetachedProcesses.layer.pipe(
        Layer.build,
        Effect.map((built) => {
            const detached = Context.get(built, DetachedProcesses);
            const held = (key: string) => detached.find(key).pipe(Effect.flatMap(Effect.fromOption));
            return {
                ...Struct.pick(detached, ['list', 'find', 'reconcile', 'stopSession']),
                claim: (key: string) =>
                    held(key).pipe(
                        Effect.flatMap(detached.claim),
                        Effect.map(({ loadId }) => loadId === detached.loadId),
                    ),
                start: (key: string, script: string) => detached.start(build(key, script)),
                startFor: Effect.fnUntraced(function* (owner: number, script: string) {
                    const [store, data] = yield* Effect.all([Store, Config.String('CLAUDE_PLUGIN_DATA')]);
                    const refusing = Store.of({ ...store, set: (key) => ModError.of({ _tag: 'Refused', event: 'store.set' }, key) });
                    const { start } = yield* DetachedProcesses.make.pipe(Effect.provideService(Store, refusing));
                    return yield* start(build('worker', script)).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromUnknown({ CLAUDE_PLUGIN_DATA: data, CLAUDE_PID: `${owner}` })));
                }),
                wait: (key: string) => held(key).pipe(Effect.flatMap(detached.wait)),
            };
        }),
    ),
    Files: FileSystem.FileSystem.useSync(({ lstat, readDirectory, readFileString, remove, stat, writeFileString }) => ({ lstat, readDirectory, readFileString, remove, stat, writeFileString })),
    Http: Effect.succeed({
        get: (url: string) => HttpClient.get(url).pipe(Effect.flatMap(({ headers, status, text }) => Effect.map(text, (body) => ({ status, color: headers['x-color'], body })))),
        abandon: (url: string) => HttpClient.get(url).pipe(Effect.timeoutOption('100 millis')),
        raw: (url: string) => HttpClientRequest.post(url).pipe(HttpClientRequest.setBody(HttpBody.raw({ any: true })), HttpClient.execute),
        send: (url: string, size: number) => HttpClientRequest.post(url).pipe(HttpClientRequest.bodyStream(Stream.make(new Uint8Array(size).fill(7), new Uint8Array([8]))), HttpClient.execute, Effect.flatMap(Struct.get('text'))),
    }),
    KeyValues: KeyValueStore.KeyValueStore.useSync(({ clear, get, set, size }) => ({ clear, get, set, size })),
    Processes: Effect.succeed({
        environment: (extendEnv: boolean) => runProcess(['env'], { env: { COLOR: 'blue', OLD: undefined }, extendEnv }).pipe(Effect.map(Struct.get('stdout'))),
        count: (size: number) => runProcess(['cksum'], { stdin: Stream.make(new Uint8Array(size).fill(11)) }).pipe(Effect.map(Struct.get('stdout'))),
        run: (...argv: readonly [string, ...string[]]) => runProcess(argv).pipe(Effect.map(Struct.get('stdout'))),
        later: (file: string) => Engine.use(({ session }) => session.waitUntil('note', Effect.sleep('300 millis').pipe(Effect.andThen(FileSystem.FileSystem.use((fs) => fs.writeFileString(file, 'done')))))),
        shell: spawn(ChildProcess.make('echo', ['hi'], { shell: true })),
        kill: Effect.gen(function* () {
            const child = yield* spawn(ChildProcess.make('bash', ['-c', 'trap "" TERM; echo ready; while :; do sleep 0.05; done']));
            yield* Stream.runHead(child.stdout);
            const start = yield* Clock.currentTimeMillis;
            yield* child.kill({ forceKillAfter: '150 millis' });
            const end = yield* Clock.currentTimeMillis;
            return { status: yield* child.exitStatus, hasWaited: end - start >= 149 };
        }),
    }),
    Scheduler: Effect.succeed({
        ticksDuring: Effect.fnUntraced(function* (steps: number, spins: number) {
            const ticks = yield* Ref.make(0);
            yield* Effect.sleep('1 millis').pipe(Effect.andThen(Ref.update(ticks, Number.increment)), Effect.forever, Effect.forkScoped);
            yield* Effect.sync(() => Iterable.reduce(Iterable.range(1, spins), 0, (sum, value) => sum + Math.sqrt(value))).pipe(Effect.repeat({ times: steps - 1 }));
            return yield* Ref.get(ticks);
        }),
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { system };
