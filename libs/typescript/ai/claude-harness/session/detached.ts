import { run } from '@rasm/process/child/run';
import { ProcessTree } from '@rasm/process/tree';
import { Array, Config, Context, Data, DateTime, Effect, FileSystem, Option, Path, Schema, SchemaTransformation, String } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';
import { HarnessError } from '#/errors';
import { Engine } from '#/session/engine';
import { Store } from '#/session/store';

// --- [TYPES] ---------------------------------------------------------------------------

type Ending = Data.TaggedEnum<{ Exited: { readonly code: number; readonly end: DateTime.Utc }; Lost: object }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const WAIT_FOR_EXIT = `exec 3<>"$1/exit" 4<"$1/exit" 3>&-
cat <&4 >/dev/null`;

// --- [MODELS] --------------------------------------------------------------------------

const Ending = Data.taggedEnum<Ending>();
const Decimal = Schema.String.check(Schema.isPattern(/^\d+$/v)).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.numberFromString));
const Pid = Decimal.check(Schema.isGreaterThan(0));
const decodeLaunched = Schema.decodeUnknownEffect(Schema.Tuple([Pid, Pid]));
const decodeCode = Schema.decodeUnknownOption(Decimal);

class Child extends Schema.Class<Child, { readonly brand: unique symbol }>('Child')({
    key: Schema.String,
    name: Schema.String,
    session: Schema.String,
    owner: Schema.Struct({ pid: Schema.Int, start: Schema.DateTimeUtcFromMillis }),
    copy: Schema.String,
    pid: Schema.Int,
    supervisor: Schema.Int,
    start: Schema.DateTimeUtcFromMillis,
    folder: Schema.String,
}) {
    // --- [PATHS]

    static readonly entry = (...parts: readonly string[]) => ['detached', ...parts].join('/');

    get entry(): string {
        return Child.entry(this.session, this.key);
    }

    get stdout(): string {
        return `${this.folder}/stdout`;
    }

    get stderr(): string {
        return `${this.folder}/stderr`;
    }

    get status(): string {
        return `${this.folder}/status`;
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Detached extends Context.Service<Detached>()('@rasm/claude-harness/session/detached', {
    make: Effect.gen(function* () {
        const [engine, store, fs, path, random, processes] = yield* Effect.all([Engine, Store, FileSystem.FileSystem, Path.Path, SecureRandom.SecureRandom, ChildProcessSpawner.ChildProcessSpawner]);
        const copy = yield* random.uuidV7();
        const read = (prefix: string) => Effect.flatMap(store.keys, (keys) => Effect.forEach(keys.filter(String.startsWith(prefix)), (entry) => store.get(entry, Child).pipe(Effect.option, Effect.map(Option.flatten)), { concurrency: 'unbounded' })).pipe(Effect.map(Array.getSomes));
        const shell = (script: string, words: readonly CommandLine.Word[], options: ChildProcess.CommandOptions = {}) => run(ChildProcess.make('bash', ['-c', script, 'bash', ...words], options)).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, processes));
        const kill = (child: Child, signal: ChildProcess.Signal) => engine.process.run(['kill', '-s', signal.replace(/^SIG/v, ''), '--', `-${child.pid}`]).pipe(Effect.ignore({ log: 'Warn', message: `signal ${signal} to process group ${child.pid} failed` }));
        const release = (child: Child) => engine.process.run(['bash', '-c', `${WAIT_FOR_EXIT}\nexec rm -rf -- "$1"`, 'bash', child.folder]).pipe(Effect.andThen(store.remove(child.entry)));
        const stop = (child: Child) => kill(child, 'SIGTERM').pipe(Effect.andThen(release(child)));
        const started = (pids: readonly number[]) => ProcessTree.started(pids).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, processes));
        return {
            copy,
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, id, claude, start] = yield* Effect.all([engine.id, Config.String('CLAUDE_PLUGIN_DATA'), random.uuidV7(), Config.Int('CLAUDE_PID'), DateTime.now]);
                const began = yield* started([claude]).pipe(Effect.flatMap((starts) => Effect.fromOption(Option.fromUndefinedOr(starts.get(claude)), () => HarnessError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${claude}`))));
                const folder = path.join(data, Child.entry(id));
                const { stdout } = yield* shell(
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
                    [folder, command.command, ...command.args],
                    command.options,
                );
                const [pid, supervisor] = yield* decodeLaunched(String.split(stdout.trim(), ' ')).pipe(Effect.mapError((error) => HarnessError.of({ _tag: 'InvalidReply', detail: stdout }, name, error)));
                const child = Child.make({ key, name, session, owner: { pid: claude, start: began }, copy, pid, supervisor, start, folder });
                yield* store.set(child.entry, Child, child).pipe(Effect.tapError(() => kill(child, 'SIGTERM')));
                return child;
            }),
            find: (key: string) => Effect.flatMap(engine.id, (session) => store.get(Child.entry(session, key), Child)),
            claim: (child: Child) =>
                store
                    .update(
                        child.entry,
                        Child,
                        Option.map((held) => Child.make({ ...held, copy })),
                    )
                    .pipe(Effect.flatMap(Effect.fromOption)),
            children: Effect.flatMap(engine.id, (session) => read(Child.entry(session, ''))),
            reconcile: Effect.gen(function* () {
                const held = yield* read(Child.entry(''));
                const starts = yield* started(held.map(({ owner }) => owner.pid));
                const orphaned = held.filter(({ owner }) => !Option.fromUndefinedOr(starts.get(owner.pid)).pipe(Option.exists((start) => DateTime.Equivalence(start, owner.start))));
                yield* Effect.forEach(orphaned, stop, { concurrency: 'unbounded', discard: true });
            }),
            wait: (child: Child) =>
                shell(`${WAIT_FOR_EXIT}\nexec cat "$1/status"`, [child.folder]).pipe(
                    Effect.flatMap(({ stdout }): Effect.Effect<Ending> =>
                        Option.match(decodeCode(stdout.trim()), {
                            onNone: () => Effect.succeed(Ending.Lost()),
                            onSome: (code) =>
                                fs.stat(child.status).pipe(
                                    Effect.option,
                                    Effect.map(Option.flatMap(({ mtime }) => mtime)),
                                    Effect.flatMap(Option.match({ onNone: () => DateTime.now, onSome: (date) => Effect.succeed(DateTime.fromDateUnsafe(date)) })),
                                    Effect.map((end) => Ending.Exited({ code, end })),
                                ),
                        }),
                    ),
                    Effect.catchReason('ExitError', 'Exited', () => Effect.succeed<Ending>(Ending.Lost())),
                ),
            kill,
            release,
            stop,
        };
    }),
}) {
    static readonly Ending = Ending;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Detached };
