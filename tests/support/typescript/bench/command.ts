import { dirname, join } from 'node:path';
import { env, platform } from 'node:process';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Record } from 'effect';
import { CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Row<E = unknown> = {
    readonly name: string;
    readonly argv: readonly [string, ...string[]];
    readonly runs: number;
    readonly setup?: string;
    readonly prepare?: string;
    readonly input?: string;
    readonly profile?: Record.ReadonlyRecord<string, string>;
    readonly oracle: (output: string, name: string) => Effect.Effect<void, E, FileSystem.FileSystem>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEPT = /^(?:PATH|HOME|USER|LANG|LC_ALL|UV_[A-Z_]+|CARGO_HOME|RUSTUP_HOME)$/u;
const METRICS = {
    darwin: ['time_wall_clock', 'time_cpu', 'memory_peak_resident', 'instructions', 'cpu_cycles'],
    linux: ['time_wall_clock', 'time_cpu', 'memory_peak_resident', 'instructions', 'cpu_cycles', 'cache_misses', 'branch_misses'],
} as const;
const TIMED = { default: true, update: true, profile: false, smoke: false } as const;
const WARMUP = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const slug = (name: string): string => name.replaceAll(/[^\w.=-]+/gu, '-');
const flag = (name: string, value: string | undefined): readonly string[] => Array.fromNullishOr(value).map((given) => `--${name}=${given}`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const CommandSession = {
    open: Effect.fnUntraced(function* ({ mode, profiles }: { readonly mode: keyof typeof TIMED; readonly profiles: string }) {
        const fs = yield* FileSystem.FileSystem;
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-commands-' });
        const timed = TIMED[mode];
        const fixed = { ...Record.filter(env, (_, key) => KEPT.test(key)), LANG: 'C.UTF-8', TMPDIR: scratch };
        const hyperfine = Effect.fnUntraced(function* <E>(row: Row<E>, words: readonly string[], added: Record.ReadonlyRecord<string, string> = {}) {
            const command = yield* Effect.fromResult(CommandLine.join(row.argv));
            return yield* run(['hyperfine', '--shell=none', '--style=none', `--metrics=${METRICS[platform === 'darwin' ? 'darwin' : 'linux'].join(',')}`, ...flag('setup', row.setup), ...flag('prepare', row.prepare), ...flag('input', row.input), `--command-name=${row.name}`, '--export-json=-', ...words, command], {
                env: { ...fixed, ...added },
                extendEnv: false,
                cwd: scratch,
            });
        });
        const traced = Effect.fnUntraced(function* <E>(row: Row<E>) {
            const output = join(scratch, 'oracle', `${slug(row.name)}.txt`);
            yield* fs.makeDirectory(dirname(output), { recursive: true });
            yield* hyperfine(row, ['--runs=1', `--output=${output}`]);
            yield* Effect.flatMap(fs.readFileString(output), (text) => row.oracle(text, row.name));
            yield* mode === 'profile' && row.profile !== undefined ? fs.makeDirectory(profiles, { recursive: true }).pipe(Effect.andThen(hyperfine(row, ['--runs=1', `--output=${join(profiles, `${slug(row.name)}.txt`)}`], row.profile))) : Effect.void;
        });
        return {
            scratch,
            measure: Effect.fnUntraced(function* <E>(rows: Array.NonEmptyReadonlyArray<Row<E>>) {
                yield* Effect.forEach(rows, traced, { discard: true });
                const measured = yield* Effect.forEach(rows, (row) => hyperfine(row, [`--runs=${timed ? row.runs : 1}`, `--warmup=${timed ? WARMUP : 0}`, '--output=null']).pipe(Effect.flatMap(({ stdout }) => Hyperfine.entries(stdout, row.name))));
                return Array.flatten(measured);
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandSession };
