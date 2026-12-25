import { runProcess } from '@rasm/process/run';
import { Signal } from '@rasm/process/signal';
import { Array, Config, Context, Data, DateTime, Duration, Effect, FileSystem, Layer, Number, Option, Path, Record, Schema, SchemaTransformation, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { ModError } from '#/errors';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';

// --- [VALUES] --------------------------------------------------------------------------

const INSTANCE = `instance() {
  { stat=$(<"/proc/$1/stat") && set -- \${stat##*) } && printf '%s:%s\\n' "$(</proc/sys/kernel/random/boot_id)" "\${20}"; } || date -j -u -f '%a %b %e %T %Y' "$(LC_ALL=C TZ=UTC ps -o lstart= -p "$1")" +%s
} 2>/dev/null`;
const RUNNING = `${INSTANCE}
for pid; do ! kill -0 "$pid" 2>/dev/null || printf '%s %s\\n' "$pid" "$(instance "$pid")"; done`;
const SIGNAL = `${INSTANCE}
folder=$1 pid=$2 instance=$3
owned() {
  now=$(instance "$pid")
  [ -d "$folder" ] && { [ -z "$now" ] || [ "$now" = "$instance" ] || { [ -z "$instance" ] && [ ! -e "$folder/status" ]; }; }
}
signal() { owned && kill -s "$1" -- "-$pid"; } 2>/dev/null
signal "$4"`;
const END = `${SIGNAL}
set -m
( exec 3<>"$folder/exit" 4<"$folder/exit" 3>&-
  read -r \${5:+-t "$5"} <&4
  signal KILL
  cat <&4
  rm -rf -- "$folder"
) </dev/null >/dev/null 2>&1 &`;
const WAIT_FOR_EXIT = `[ ! -p "$1/exit" ] || { exec 3<>"$1/exit" 4<"$1/exit" 3>&- && cat <&4 >/dev/null; } || exit`;

// --- [TYPES] ---------------------------------------------------------------------------

type Ending = Data.TaggedEnum<{ Exited: { readonly code: number; readonly end: DateTime.Utc }; Lost: object }>;

const Ending = Data.taggedEnum<Ending>();

const Instance = Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')));
const Stored = Schema.Struct({ key: Schema.String, name: Schema.String, session: Schema.String, owner: Schema.Struct({ pid: Schema.Int, instance: Instance }), loadId: Schema.String, pid: Schema.Int, instance: Instance, supervisor: Schema.Int, start: Schema.DateTimeUtcFromMillis, folder: Schema.String }).pipe(
    Schema.encodeKeys({ loadId: 'copy' }),
);
const outputsIn = (folder: string) => ({ stdout: `${folder}/stdout`, stderr: `${folder}/stderr` });
const Child = Stored.pipe(Schema.decodeTo(Schema.toType(Schema.Struct({ ...Stored.to.fields, stdout: Schema.String, stderr: Schema.String })), SchemaTransformation.transform({ decode: (held) => ({ ...held, ...outputsIn(held.folder) }), encode: Struct.omit(['stdout', 'stderr']) })));

class DetachedProcesses extends Context.Service<DetachedProcesses>()('@rasm/claude-mods/session/detached-processes/DetachedProcesses', {
    make: Effect.gen(function* () {
        const [engine, store, fs, path, random, processes] = yield* Effect.all([Engine, Store, FileSystem.FileSystem, Path.Path, SecureRandom.SecureRandom, ChildProcessSpawner.ChildProcessSpawner]);
        const loadId = yield* random.uuidV7();
        const withSpawner = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, processes);
        const keyOf = ({ session, key }: Pick<typeof Child.Type, 'key' | 'session'>) => `detached/${session}/${key}`;
        const readStored = Effect.fnUntraced(function* (prefix: string) {
            const keys = yield* engine.store.keys();
            const held = yield* Effect.forEach(keys.filter(String.startsWith(prefix)), (key) => Effect.option(store.get(key, Child)), { concurrency: 'unbounded' });
            return Array.getSomes(held.map(Option.flatten));
        });
        const list = Effect.flatMap(engine.session.id(), (session) => readStored(keyOf({ session, key: '' })));
        const signaling = (script: string, { folder, instance, pid }: typeof Child.Type, signal: ChildProcess.Signal, ...rest: readonly string[]) => ['bash', '-c', script, 'bash', folder, `${pid}`, instance, encodeSignal(signal), ...rest] as const;
        const ending = (script: string, child: typeof Child.Type, forceKillAfter: Duration.Input = '5 seconds') => {
            const grace = Duration.fromInputUnsafe(forceKillAfter);
            return signaling(script, child, 'SIGTERM', Duration.isFinite(grace) ? `${Math.ceil(Duration.toSeconds(grace))}` : '');
        };
        const stopUnwatched = (child: typeof Child.Type) => Effect.andThen(engine.process.run(ending(END, child)), engine.store.delete(keyOf(child)));
        const stop = (child: typeof Child.Type, { forceKillAfter }: Pick<ChildProcess.KillOptions, 'forceKillAfter'> = {}) => Effect.andThen(runProcess(ending(`${END}\nwait`, child, forceKillAfter)), engine.store.delete(keyOf(child))).pipe(withSpawner);
        const stopAll = Effect.forEach((child: typeof Child.Type) => stop(child), { concurrency: 'unbounded', discard: true });
        const stopOrphans = Effect.fnUntraced(function* (held: Array.NonEmptyReadonlyArray<typeof Child.Type>) {
            const running = yield* readRunning(...Array.dedupe(Array.map(held, ({ owner }) => owner.pid)));
            yield* stopAll(held.filter(({ owner }) => !Option.exists(Record.get(running, `${owner.pid}`), (instance) => instance === owner.instance || instance === '' || owner.instance === '')));
        }, withSpawner);
        const reconcile = Effect.flatMap(readStored('detached/'), Array.match({ onEmpty: () => Effect.void, onNonEmpty: stopOrphans }));
        yield* engine.session.onEnd(() => Effect.flatMap(list, Effect.forEach(stopUnwatched, { concurrency: 'unbounded', discard: true })));
        yield* Effect.forkScoped(Effect.ignore(reconcile, { log: 'Warn', message: 'ending orphaned processes failed' }));
        return {
            loadId,
            list,
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, id, ownerPid, start] = yield* Effect.all([engine.session.id(), Config.String('CLAUDE_PLUGIN_DATA'), random.uuidV7(), Config.Int('CLAUDE_PID'), DateTime.now]);
                const running = yield* readRunning(ownerPid);
                const owner = yield* Effect.fromOption(Record.get(running, `${ownerPid}`), () => ModError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${ownerPid}`));
                const folder = path.join(data, 'detached', id);
                const { text } = yield* runProcess(
                    ChildProcess.make(
                        'bash',
                        [
                            '-c',
                            `${INSTANCE}
folder=$1; shift
mkdir -p "$folder" && mkfifo "$folder/started" "$folder/exit" || exit
set -m
( exec 3<>"$folder/exit"
  set -m
  "$@" 3>&- </dev/null >"$folder/stdout" 2>"$folder/stderr" &
  child=$!
  printf '%s %s\\n' "$child" "$(instance "$child")" >"$folder/started"
  wait "$child"
  printf '%s\\n' "$?" >"$folder/status.part" && mv -f "$folder/status.part" "$folder/status"
) </dev/null >/dev/null 2>&1 &
read -r child instance <"$folder/started"
rm -f "$folder/started"
printf '%s %s %s\\n' "$child" "$!" "$instance"`,
                            'bash',
                            folder,
                            command.command,
                            ...command.args,
                        ],
                        command.options,
                    ),
                );
                const [first = '', second = '', instance = ''] = text.split(' ');
                const { pid, supervisor } = yield* Effect.fromOption(Option.all({ pid: Number.parse(first), supervisor: Number.parse(second) }), () => ModError.of({ _tag: 'InvalidReply', detail: text }, name));
                const child = { key, name, session, owner: { pid: ownerPid, instance: owner }, loadId, pid, instance, supervisor, start, folder, ...outputsIn(folder) };
                yield* Effect.tapError(store.set(keyOf(child), Child, child), () => stopUnwatched(child));
                return child;
            }, withSpawner),
            find: (key: string) => Effect.flatMap(engine.session.id(), (session) => store.get(keyOf({ session, key }), Child)),
            claim: (child: typeof Child.Type) =>
                Effect.flatMap(
                    store.update(
                        keyOf(child),
                        Child,
                        Option.map((held) => ({ ...held, loadId })),
                    ),
                    Effect.fromOption,
                ),
            wait: (child: typeof Child.Type) =>
                runProcess(['bash', '-c', `${WAIT_FOR_EXIT}\n[ ! -e "$1/status" ] || exec cat "$1/status"`, 'bash', child.folder]).pipe(
                    Effect.flatMap(({ text }) =>
                        Effect.map(Effect.all([Effect.option(fs.stat(path.join(child.folder, 'status'))), DateTime.now]), ([status, now]): Ending =>
                            Option.match(Number.parse(text), {
                                onNone: () => Ending.Lost(),
                                onSome: (code) =>
                                    Ending.Exited({
                                        code,
                                        end: Option.match(
                                            Option.flatMap(status, ({ mtime }) => mtime),
                                            { onNone: () => now, onSome: DateTime.fromDateUnsafe },
                                        ),
                                    }),
                            }),
                        ),
                    ),
                    withSpawner,
                ),
            kill: (child: typeof Child.Type, signal: ChildProcess.Signal) => Effect.ignore(engine.process.run(signaling(SIGNAL, child, signal)), { log: 'Warn', message: `signal ${signal} to process group ${child.pid} failed` }),
            release: (child: typeof Child.Type) => Effect.andThen(runProcess(['bash', '-c', `${WAIT_FOR_EXIT}\nexec rm -rf -- "$1"`, 'bash', child.folder]), engine.store.delete(keyOf(child))).pipe(withSpawner),
            stop,
            stopSession: Effect.flatMap(list, stopAll),
            reconcile,
        };
    }),
}) {
    static readonly Child = Child;
    static readonly Ending = Ending;
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeSignal = Schema.encodeSync(Signal);

const readRunning = (...pids: readonly number[]) =>
    Effect.map(runProcess(['bash', '-c', RUNNING, 'bash', ...pids.map((pid) => `${pid}`)]), ({ lines }) =>
        Record.fromEntries(
            lines.map((line) => {
                const [pid = '', instance = ''] = line.split(' ');
                return [pid, instance] as const;
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcesses };
