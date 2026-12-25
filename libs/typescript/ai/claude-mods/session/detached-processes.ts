import { runProcess } from '@rasm/process/run';
import { Signal } from '@rasm/process/signal';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { Array, Config, Context, Data, DateTime, Effect, FileSystem, Layer, Number, Option, Path, Predicate, Schema, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { ModError } from '#/errors';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';

// --- [VALUES] --------------------------------------------------------------------------

const WAIT_FOR_EXIT = `exec 3<>"$1/exit" 4<"$1/exit" 3>&-
cat <&4 >/dev/null`;

// --- [TYPES] ---------------------------------------------------------------------------

type Ending = Data.TaggedEnum<{ Exited: { readonly code: number; readonly end: DateTime.Utc }; Lost: object }>;

const Ending = Data.taggedEnum<Ending>();
const Child = Schema.Struct({ key: Schema.String, name: Schema.String, session: Schema.String, owner: Schema.Struct({ pid: Schema.Int, start: Schema.DateTimeUtcFromMillis }), loadId: Schema.String, pid: Schema.Int, supervisor: Schema.Int, start: Schema.DateTimeUtcFromMillis, folder: Schema.String }).pipe(
    Schema.encodeKeys({ loadId: 'copy' }),
);

class DetachedProcesses extends Context.Service<DetachedProcesses>()('@rasm/claude-mods/session/detached-processes/DetachedProcesses', {
    make: Effect.gen(function* () {
        const [engine, store, fs, path, random, processes, table] = yield* Effect.all([Engine, Store, FileSystem.FileSystem, Path.Path, SecureRandom.SecureRandom, ChildProcessSpawner.ChildProcessSpawner, ProcessTable]);
        const loadId = yield* random.uuidV7();
        const running = Effect.provideService(ProcessTree.read, ProcessTable, table);
        const spawning = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, processes);
        const entry = ({ session, key }: Pick<typeof Child.Type, 'key' | 'session'>) => `detached/${session}/${key}`;
        const stored = (prefix: string) => Effect.flatMap(store.keys, (keys) => Effect.forEach(keys.filter(String.startsWith(prefix)), (held) => Effect.option(store.get(held, Child)), { concurrency: 'unbounded' })).pipe(Effect.map((held) => Array.getSomes(held.map(Option.flatten))));
        const list = Effect.flatMap(engine.session.id, (session) => stored(entry({ session, key: '' })));
        const kill = ({ pid }: Pick<typeof Child.Type, 'pid'>, signal: ChildProcess.Signal) => Effect.ignore(engine.process.run(['kill', '-s', encodeSignal(signal), '--', `-${pid}`]), { log: 'Warn', message: `signal ${signal} to process group ${pid} failed` });
        const release = (child: typeof Child.Type) => Effect.andThen(engine.process.run(['bash', '-c', `${WAIT_FOR_EXIT}\nexec rm -rf -- "$1"`, 'bash', child.folder]), store.remove(entry(child)));
        const stop = (child: typeof Child.Type) => Effect.andThen(kill(child, 'SIGTERM'), release(child));
        const stopAll = Effect.forEach(stop, { concurrency: 'unbounded', discard: true });
        return {
            loadId,
            list,
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, id, claude, start] = yield* Effect.all([engine.session.id, Config.String('CLAUDE_PLUGIN_DATA'), random.uuidV7(), Config.Int('CLAUDE_PID'), DateTime.now]);
                const { started } = yield* Effect.flatMap(running, (tree) => Effect.fromOption(tree.get(claude), () => ModError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${claude}`)));
                const folder = path.join(data, 'detached', id);
                const { stdout } = yield* runProcess(
                    ChildProcess.make(
                        'bash',
                        [
                            '-c',
                            `folder=$1; shift
mkdir -p "$folder" && mkfifo "$folder/started" "$folder/exit" || exit
set -m
( exec 3<>"$folder/exit"
  set -m
  "$@" 3>&- </dev/null >"$folder/stdout" 2>"$folder/stderr" &
  child=$!
  printf '%s\\n' "$child" >"$folder/started"
  wait "$child"
  printf '%s\\n' "$?" >"$folder/status.part" && mv -f "$folder/status.part" "$folder/status"
) </dev/null >/dev/null 2>&1 &
read -r child <"$folder/started"
rm -f "$folder/started"
printf '%s %s\\n' "$child" "$!"`,
                            'bash',
                            folder,
                            command.command,
                            ...command.args,
                        ],
                        command.options,
                    ),
                );
                const [pid, supervisor] = yield* Effect.fromOption(
                    Option.filter(
                        Option.all(
                            stdout
                                .trim()
                                .split(' ')
                                .map((word) => Number.parse(word)),
                        ),
                        Predicate.isTupleOf(2),
                    ),
                    () => ModError.of({ _tag: 'InvalidReply', detail: stdout }, name),
                );
                const child = Child.make({ key, name, session, owner: { pid: claude, start: started }, loadId, pid, supervisor, start, folder });
                yield* Effect.tapError(store.set(entry(child), Child, child), () => kill(child, 'SIGTERM'));
                return child;
            }, spawning),
            find: (key: string) => Effect.flatMap(engine.session.id, (session) => store.get(entry({ session, key }), Child)),
            claim: (child: typeof Child.Type) =>
                Effect.flatMap(
                    store.update(
                        entry(child),
                        Child,
                        Option.map((held) => ({ ...held, loadId })),
                    ),
                    Effect.fromOption,
                ),
            wait: (child: typeof Child.Type) =>
                runProcess(['bash', '-c', `${WAIT_FOR_EXIT}\nexec cat "$1/status"`, 'bash', child.folder]).pipe(
                    Effect.flatMap(({ stdout }) => Effect.fromOption(Number.parse(stdout.trim()))),
                    Effect.flatMap((code) => Effect.map(Effect.all([Effect.option(fs.stat(path.join(child.folder, 'status'))), DateTime.now]), ([status, now]): Ending => Ending.Exited({ code, end: Option.flatMap(status, ({ mtime }) => Option.map(mtime, DateTime.fromDateUnsafe)).pipe(Option.getOrElse(() => now)) }))),
                    Effect.catchTag('NoSuchElementError', () => Effect.succeed(Ending.Lost())),
                    Effect.catchReason('ProcessError', 'Exited', () => Effect.succeed(Ending.Lost())),
                    spawning,
                ),
            kill,
            release,
            stop,
            stopSession: Effect.flatMap(list, stopAll),
            reconcile: Effect.flatMap(stored('detached/'), Array.match({ onEmpty: () => Effect.void, onNonEmpty: (held) => Effect.flatMap(running, (tree) => stopAll(held.filter(({ owner }) => !Option.exists(tree.get(owner.pid), ({ started }) => DateTime.Equivalence(started, owner.start))))) })).pipe(spawning),
        };
    }),
}) {
    static readonly Child = Child;
    static readonly Ending = Ending;
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeSignal = Schema.encodeSync(Signal);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcesses };
