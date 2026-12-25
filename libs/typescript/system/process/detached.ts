import { DateTime, Duration, Effect, FileSystem, Number, Option, Schema, String } from 'effect';
import { ChildProcess } from 'effect/process';
import { runProcess } from '#/run';
import { Signal } from '#/signal';

// --- [VALUES] --------------------------------------------------------------------------

const ATTACH = `folder=$1 pid=$2
export TZ=UTC LC_ALL=C
printf -v start '%(%a %b %e %T %Y)T' "$3"
[ -p "$folder/exit" ] && exec 3<>"$folder/exit" 4<"$folder/exit" 3>&-
orphaned() { read -t 0 -u 4; }
running() {
  [ -p "$folder/exit" ] && [ ! -e "$folder/status" ] || return
  orphaned || return 0
  local at
  read -r at <<<"$(ps -o lstart= -p "$pid" 2>/dev/null)"
  [ "$at" = "$start" ]
}
send() { ! running || kill -s "$1" -- "-$pid" || ! ps -p "$pid" >/dev/null 2>&1; }`;
const SIGNAL = `${ATTACH}
send "$4"`;
const STOP = `${ATTACH}
if running; then
  send TERM
  if orphaned; then sleep "$4"; else read -r -t "$4" -u 4; fi
  send KILL || exit
  cat <&4 >/dev/null
fi
rm -rf -- "$folder"`;
const LONGEST = Duration.seconds(2 ** 31 - 1);

// --- [TYPES] ---------------------------------------------------------------------------

class DetachedProcess extends Schema.Class<DetachedProcess, { readonly brand: unique symbol }>('@rasm/process/detached/DetachedProcess')({ pid: Schema.Int, start: Schema.DateTimeUtcFromMillis, folder: Schema.String }) {
    static readonly start = Effect.fn('DetachedProcess.start')(function* ({ command, args, options }: ChildProcess.StandardCommand, folder: string) {
        const before = yield* DateTime.now;
        const { text } = yield* runProcess(
            ChildProcess.make(
                'bash',
                [
                    '-c',
                    `((BASH_VERSINFO[0] > 3)) || { echo "bash 4 or newer is needed, found $BASH_VERSION" >&2; exit 1; }
folder=$1; shift
mkdir -p "$folder" && mkfifo "$folder/started" "$folder/exit" || exit
set -m
( exec 3<>"$folder/exit"
  set -m
  "$@" 3>&- </dev/null >"$folder/stdout" 2>"$folder/stderr" &
  child=$!
  printf '%s %s\\n' "$child" "$(TZ=UTC LC_ALL=C ps -o lstart= -p "$child" 2>/dev/null)" >"$folder/started"
  wait "$child"
  printf '%s\\n' "$?" >"$folder/status.part" && mv -f "$folder/status.part" "$folder/status"
) </dev/null >/dev/null 2>&1 &
read -r child start <"$folder/started"
rm -f "$folder/started"
printf '%s %s\\n' "$start" "$child"`,
                    'bash',
                    folder,
                    command,
                    ...args,
                ],
                options,
            ),
        );
        const [start, , pid] = yield* Effect.orDie(decodeLaunched(text));
        return DetachedProcess.make({ pid, start: Option.getOrElse(DateTime.make(start), () => before), folder });
    });

    get stdout() {
        return `${this.folder}/stdout`;
    }

    get stderr() {
        return `${this.folder}/stderr`;
    }

    wait() {
        const { folder } = this;
        const read = FileSystem.FileSystem.use((fs) => Effect.all([fs.readFileString(`${folder}/status`), fs.stat(`${folder}/status`)])).pipe(
            Effect.map(([status, { mtime }]) => Option.all({ code: Number.parse(String.trim(status)), end: Option.map(mtime, DateTime.fromDateUnsafe) })),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        const awaitEnd = runProcess(['bash', '-c', '[ ! -p "$1/exit" ] || { exec 3<>"$1/exit" 4<"$1/exit" 3>&-; cat <&4 >/dev/null; }', 'bash', folder]);
        return read.pipe(
            Effect.filterOrElse(Option.isSome, () => Effect.andThen(awaitEnd, read)),
            Effect.withSpan('DetachedProcess.wait'),
        );
    }

    signal(name: ChildProcess.Signal) {
        return this.#attach(SIGNAL, encodeSignal(name)).pipe(Effect.withSpan('DetachedProcess.signal'));
    }

    stop({ forceKillAfter = '5 seconds' }: Pick<ChildProcess.KillOptions, 'forceKillAfter'> = {}) {
        return this.#attach(STOP, `${Duration.toSeconds(Duration.min(Duration.fromInputUnsafe(forceKillAfter), LONGEST))}`).pipe(Effect.withSpan('DetachedProcess.stop'));
    }

    #attach(script: string, word: string) {
        return Effect.asVoid(runProcess(['bash', '-c', script, 'bash', this.folder, `${this.pid}`, `${Math.floor(DateTime.toEpochMillis(this.start) / 1000)}`, word]));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeSignal = Schema.encodeSync(Signal);
const decodeLaunched = Schema.decodeUnknownEffect(Schema.TemplateLiteralParser([Schema.String, ' ', Schema.FiniteFromString]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcess };
