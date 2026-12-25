import { DateTime, Duration, Effect, FileSystem, Number, Option, Record, Schema, String } from 'effect';
import { ChildProcess } from 'effect/process';
import { runProcess } from '#/run';
import { Signal } from '#/signal';

// --- [VALUES] --------------------------------------------------------------------------

const IDENTIFY = `identify() {
  local boot stat
  read -r boot 2>/dev/null </proc/sys/kernel/random/boot_id && stat=$(cat "/proc/$1/stat" 2>/dev/null) || return
  set -- \${stat##*) }
  printf '%s:%s' "$boot" "\${20}"
}
start_of() { TZ=UTC LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null; }`;
const ATTACH = `${IDENTIFY}
folder=$1 pid=$2 instance=$4
TZ=UTC LC_ALL=C printf -v start '%(%a %b %e %T %Y)T' "$3"
[ -p "$folder/exit" ] && exec 3<>"$folder/exit" 4<"$folder/exit" 3>&-
orphaned() { read -t 0 -u 4; }
running() {
  [ -p "$folder/exit" ] && [ ! -e "$folder/status" ] || return
  orphaned || return 0
  case $instance in
    *:*) [ "$(identify "$pid")" = "$instance" ] ;;
    *) local at; read -r at <<<"$(start_of "$pid")"; [ "$at" = "$start" ] ;;
  esac
}
send() { ! running || kill -s "$1" -- "-$pid" || ! ps -p "$pid" >/dev/null 2>&1; }`;
const SIGNAL = `${ATTACH}
send "$5"`;
const STOP = `${ATTACH}
if running; then
  send TERM
  if orphaned; then sleep "$5"; else read -r -t "$5" -u 4; fi
  send KILL || exit
  cat <&4 >/dev/null
fi
rm -rf -- "$folder"`;
const LONGEST = Duration.seconds(2 ** 31 - 1);

// --- [TYPES] ---------------------------------------------------------------------------

class DetachedProcess extends Schema.Class<DetachedProcess, { readonly brand: unique symbol }>('@rasm/process/detached/DetachedProcess')({ pid: Schema.Int, start: Schema.DateTimeUtcFromMillis, folder: Schema.String, instance: Schema.optionalKey(Schema.String) }) {
    static readonly start = Effect.fn('DetachedProcess.start')(function* ({ command, args, options }: ChildProcess.StandardCommand, folder: string) {
        const before = yield* DateTime.now;
        const { text } = yield* runProcess(
            ChildProcess.make(
                'bash',
                [
                    '-c',
                    `((BASH_VERSINFO[0] > 3)) || { echo "bash 4 or newer is needed, found $BASH_VERSION" >&2; exit 1; }
${IDENTIFY}
folder=$1; shift
mkdir -p "$folder" && mkfifo "$folder/started" "$folder/exit" || exit
set -m
( exec 3<>"$folder/exit"
  set -m
  "$@" 3>&- </dev/null >"$folder/stdout" 2>"$folder/stderr" &
  child=$!
  printf '%s|%s|%s\\n' "$child" "$(identify "$child")" "$(start_of "$child")" >"$folder/started"
  wait "$child"
  printf '%s\\n' "$?" >"$folder/status.part" && mv -f "$folder/status.part" "$folder/status"
) </dev/null >/dev/null 2>&1 &
read -r launched <"$folder/started"
rm -f "$folder/started"
printf '%s\\n' "$launched"`,
                    'bash',
                    folder,
                    command,
                    ...args,
                ],
                options,
            ),
        );
        const [pid, , identity, , stated] = yield* Effect.orDie(decodeLaunched(text));
        const start = DateTime.make(stated);
        const instance = identity === '' ? Option.map(start, secondsOf) : Option.some(identity);
        return DetachedProcess.make({ pid, start: Option.getOrElse(start, () => before), folder, ...Record.getSomes({ instance }) });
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
        return Effect.asVoid(runProcess(['bash', '-c', script, 'bash', this.folder, `${this.pid}`, secondsOf(this.start), this.instance ?? '', word]));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const secondsOf = (time: DateTime.Utc) => `${Math.floor(DateTime.toEpochMillis(time) / 1000)}`;
const encodeSignal = Schema.encodeSync(Signal);
const decodeLaunched = Schema.decodeUnknownEffect(Schema.TemplateLiteralParser([Schema.FiniteFromString, '|', Schema.String, '|', Schema.String]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcess };
