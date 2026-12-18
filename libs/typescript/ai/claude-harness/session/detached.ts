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

const ENTRY = 'detached';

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

    static readonly entry = (session: string, key: string) => [ENTRY, session, key].join('/');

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
        const read = (entries: readonly string[]) => Effect.forEach(entries, (entry) => store.get(entry, Child).pipe(Effect.option, Effect.map(Option.flatten)), { concurrency: 'unbounded' }).pipe(Effect.map(Array.getSomes));
        const shell = (script: string, words: readonly CommandLine.Word[], options: ChildProcess.CommandOptions = {}) => run(ChildProcess.make('bash', ['-c', script, 'bash', ...words], options)).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, processes));
        const kill = (child: Child, signal: ChildProcess.Signal) => engine.process.run(['kill', '-s', signal.replace(/^SIG/v, ''), '--', `-${child.pid}`]).pipe(Effect.ignore({ log: 'Warn', message: `signal ${signal} to process group ${child.pid} failed` }));
        const release = (child: Child) =>
            engine.process
                .run([
                    'bash',
                    '-c',
                    `exec 3<>"$1/exit" 4<"$1/exit" 3>&-
cat <&4 >/dev/null
exec rm -rf -- "$1"`,
                    'bash',
                    child.folder,
                ])
                .pipe(Effect.andThen(store.remove(child.entry)));
        const started = (pids: readonly number[]) => ProcessTree.started(pids).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, processes));
        return {
            copy,
            start: Effect.fnUntraced(function* ({ key, name, command }: { readonly key: string; readonly name: string; readonly command: ChildProcess.StandardCommand }) {
                const [session, data, id, claude, start] = yield* Effect.all([engine.id, Config.String('CLAUDE_PLUGIN_DATA'), random.uuidV7(), Config.Int('CLAUDE_PID'), DateTime.now]);
                const owner = {
                    pid: claude,
                    start: yield* started([claude]).pipe(
                        Effect.flatMap((starts) =>
                            Option.fromUndefinedOr(starts.get(claude)).pipe(
                                Effect.fromOption,
                                Effect.mapError(() => HarnessError.of({ _tag: 'Unconfigured', missing: ['CLAUDE_PID'] }, `process ${claude}`)),
                            ),
                        ),
                    ),
                };
                const folder = path.join(data, 'detached', id);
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
                const child = Child.make({ key, name, session, owner, copy, pid, supervisor, start, folder });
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
            children: Effect.all([engine.id, store.keys]).pipe(Effect.flatMap(([session, keys]) => read(keys.filter(String.startsWith(Child.entry(session, '')))))),
            reconcile: Effect.gen(function* () {
                const held = yield* Effect.flatMap(store.keys, (keys) => read(keys.filter(String.startsWith(`${ENTRY}/`))));
                const starts = yield* started(held.map(({ owner }) => owner.pid));
                const orphaned = held.filter(({ owner }) => !Option.fromUndefinedOr(starts.get(owner.pid)).pipe(Option.exists((start) => DateTime.Equivalence(start, owner.start))));
                yield* Effect.forEach(orphaned, (child) => kill(child, 'SIGTERM').pipe(Effect.andThen(release(child))), { concurrency: 'unbounded', discard: true });
            }),
            wait: (child: Child) =>
                shell(
                    `exec 3<>"$1/exit" 4<"$1/exit" 3>&-
cat <&4 >/dev/null
exec cat "$1/status"`,
                    [child.folder],
                ).pipe(
                    Effect.flatMap(({ stdout }): Effect.Effect<Ending> =>
                        Option.match(decodeCode(stdout.trim()), {
                            onNone: () => Effect.succeed(Ending.Lost()),
                            onSome: (code) =>
                                fs.stat(child.status).pipe(
                                    Effect.option,
                                    Effect.flatMap((info) =>
                                        info.pipe(
                                            Option.flatMap(({ mtime }) => mtime),
                                            Option.match({ onNone: () => DateTime.now, onSome: (date) => Effect.succeed(DateTime.fromDateUnsafe(date)) }),
                                        ),
                                    ),
                                    Effect.map((end) => Ending.Exited({ code, end })),
                                ),
                        }),
                    ),
                    Effect.catchReason('ExitError', 'Exited', () => Effect.succeed<Ending>(Ending.Lost())),
                ),
            kill,
            release,
        };
    }),
}) {
    static readonly Ending = Ending;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Detached };
