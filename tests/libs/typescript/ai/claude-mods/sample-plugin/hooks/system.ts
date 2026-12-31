import { Engine } from '@rasm/claude-mods/session/engine';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { Array, Clock, Config, Effect, FileSystem, Iterable, Number, Ref, Schedule, Stream, Struct } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess } from 'effect/process';
import { organizeFiles } from '#/sample-plugin/hooks/organize-files';

// --- [TYPES] ---------------------------------------------------------------------------

class Form extends Map<string, string> {
    override readonly [Symbol.toStringTag] = 'FormData';

    append(name: string, value: string): void {
        this.set(name, value);
    }

    getAll(name: string): readonly string[] {
        return Array.fromNullishOr(this.get(name));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BODIES = {
    bytes: (bytes: Uint8Array<ArrayBuffer>) => HttpClientRequest.bodyUint8Array(bytes),
    form: (bytes: Uint8Array<ArrayBuffer>) => HttpClientRequest.bodyFormData(new Form([['shade', new TextDecoder().decode(bytes)]])),
    stream: (bytes: Uint8Array<ArrayBuffer>) => HttpClientRequest.bodyStream(Stream.make(bytes.subarray(0, 9), bytes.subarray(9))),
};

const system = {
    Files: FileSystem.FileSystem,
    Folders: Effect.succeed({ organize: organizeFiles }),
    Http: Effect.succeed({
        abandon: (url: string) => HttpClient.get(url).pipe(Effect.timeoutOption('100 millis')),
        get: (url: string, init: (typeof Engine.RequestInit)['Service'] = {}) =>
            HttpClient.get(url).pipe(
                Effect.flatMap(({ headers, status, text }) => Effect.map(text, (body) => ({ status, color: headers['x-color'], body }))),
                Effect.provideService(Engine.RequestInit, init),
            ),
        raw: (url: string) => HttpClientRequest.post(url).pipe(HttpClientRequest.setBody(HttpBody.raw({ any: true })), HttpClient.execute),
        send: (url: string, form: keyof typeof BODIES, size: number) => HttpClientRequest.post(url).pipe(BODIES[form](new Uint8Array(size).fill(7)), HttpClient.execute, Effect.flatMap(Struct.get('text'))),
    }),
    KeyValues: KeyValueStore.KeyValueStore,
    Processes: Effect.succeed({
        count: (size: number) => runProcess(['cksum'], { stdin: Stream.make(new Uint8Array(size).fill(11)) }).pipe(Effect.map(Struct.get('text'))),
        environment: (extendEnv: boolean) => runProcess(['env'], { env: { COLOR: 'blue', OLD: undefined }, extendEnv }).pipe(Effect.map(Struct.get('text'))),
        filesHeldOpen: Effect.fnUntraced(function* (file: string) {
            const child = yield* ChildProcess.make('bash', ['-c', 'exec 9>>"$1"; echo ready; sleep 30', 'bash', file]);
            yield* Stream.runHead(child.stdout);
            const [table, engine] = yield* Effect.all([ProcessTable, Config.Int('CLAUDE_PID')]);
            const processes = (yield* table.processes).filter(({ pid }) => pid === child.pid || pid === engine);
            const openFiles = yield* table.filesOpenForWrite(processes);
            return { searched: processes.length, paths: openFiles.map(({ path }) => path) };
        }, Effect.provide(ProcessTable.layer)),
        idOfClosed: ChildProcess.make('sh', ['-c', 'echo $$; exec sleep 30']).pipe(
            Effect.flatMap(({ stdout }) => stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead)),
            Effect.flatMap(Effect.fromOption),
            Effect.scoped,
        ),
        kill: Effect.gen(function* () {
            const child = yield* ChildProcess.make('bash', ['-c', 'trap "" TERM; echo ready; while :; do sleep 0.05; done']);
            yield* Stream.runHead(child.stdout);
            const start = yield* Clock.currentTimeMillis;
            yield* child.kill({ forceKillAfter: '150 millis' });
            const end = yield* Clock.currentTimeMillis;
            return { status: yield* child.exitStatus, hasWaited: end - start >= 149 };
        }),
        later: (file: string) => Engine.use(({ session }) => session.waitUntil(Effect.sleep('300 millis').pipe(Effect.andThen(FileSystem.FileSystem.use((fs) => fs.writeFileString(file, 'done')))), { label: 'note' })),
        run: (...argv: readonly [string, ...string[]]) => runProcess(argv).pipe(Effect.map(Struct.get('text'))),
        shell: ChildProcess.make('echo', ['hi'], { shell: true }),
    }),
    Prompts: Engine.useSync(({ prompt, session }) => ({ submitLater: (text: string) => session.waitUntil(Effect.retry(prompt.submit({ text }), { while: ({ reason }) => reason._tag === 'Failed', schedule: Schedule.spaced('10 millis') }), { label: 'prompt' }) })),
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
