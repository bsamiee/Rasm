import { join } from 'node:path';
import { env, platform } from 'node:process';
import { Hyperfine } from '@rasm/nx/benchmark/hyperfine';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Record } from 'effect';
import { CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Benchmark = Effect.Success<ReturnType<typeof Hyperfine.entries>>[number];
type Expansion = { readonly values: Record.ReadonlyRecord<string, string>; readonly output: string };
type Row = {
    readonly name: string;
    readonly argv: readonly [string, ...string[]];
    readonly runs: number;
    readonly parameters?: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>>;
    readonly setup?: string;
    readonly prepare?: string;
    readonly input?: string;
    readonly variables?: Record.ReadonlyRecord<string, string>;
    readonly profile?: Record.ReadonlyRecord<string, string>;
    readonly oracle: (expansions: Array.NonEmptyReadonlyArray<Expansion>, name: string) => Effect.Effect<void, NxError, FileSystem.FileSystem>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEPT = /^(?:PATH|HOME|USER|LANG|LC_ALL|UV_[A-Z_]+|CARGO_HOME|RUSTUP_HOME)$/u;
const METRICS = {
    darwin: ['time_wall_clock', 'time_cpu', 'memory_peak_resident', 'instructions', 'cpu_cycles'],
    linux: ['time_wall_clock', 'time_cpu', 'memory_peak_resident', 'instructions', 'cpu_cycles', 'cache_references', 'cache_misses', 'branch_misses'],
} as const;
const PLANS = {
    default: { rounds: 3, warmup: 3, timed: true },
    update: { rounds: 3, warmup: 3, timed: true },
    profile: { rounds: 1, warmup: 0, timed: false },
    smoke: { rounds: 1, warmup: 0, timed: false },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const slug = (name: string): string => name.replaceAll(/[^\w.=-]+/gu, '-');
const flag = (name: string, value: string | undefined): ReadonlyArray<string> => Array.fromNullishOr(value).map((given) => `--${name}=${given}`);
const expanded = (parameters: Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<string>>): Array.NonEmptyReadonlyArray<Record.ReadonlyRecord<string, string>> =>
    Record.toEntries(parameters).reduce<Array.NonEmptyReadonlyArray<Record.ReadonlyRecord<string, string>>>((rows, [key, values]) => Array.flatMap(rows, (row) => Array.map(values, (value) => ({ ...row, [key]: value }))), [{}]);
const named = (name: string, values: Record.ReadonlyRecord<string, string>): string => Record.reduce(values, name, (held, value, key) => held.replaceAll(`{${key}}`, value));

const pooled = (rounds: Array.NonEmptyReadonlyArray<ReadonlyArray<Benchmark>>, subject: string) =>
    Effect.forEach(Array.headNonEmpty(rounds), ({ name, metrics }) => {
        const later = Array.tailNonEmpty(rounds).map((round) => Array.findFirst(round, (entry) => entry.name === name));
        const keys = Record.keys(metrics).toSorted().join(',');
        return later.every((entry) => Option.exists(entry, (held) => Record.keys(held.metrics).toSorted().join(',') === keys))
            ? Effect.succeed({
                  name,
                  metrics: Record.map(metrics, ({ samples, ...meta }, key) => {
                      const series = Array.prepend(Array.getSomes(later.map((entry) => Option.flatMapNullishOr(entry, (held) => held.metrics[key]?.samples))), samples);
                      return { ...meta, samples: Array.flatten(series), ...(series.length > 1 && { rounds: series }) };
                  }),
              })
            : Effect.fail(NxError.of({ _tag: 'Mismatch', field: `metrics of ${name}`, expected: keys, actual: 'a round with another metric set' }, subject));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const CommandSession = {
    open: Effect.fnUntraced(function* ({ mode, profiles }: { readonly mode: keyof typeof PLANS; readonly profiles: string }) {
        const fs = yield* FileSystem.FileSystem;
        const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-commands-' });
        const plan = PLANS[mode];
        const fixed = { ...Record.filter(env, (_, key) => KEPT.test(key)), LANG: 'C.UTF-8', TMPDIR: scratch };
        const hyperfine = Effect.fnUntraced(function* (row: Row, words: ReadonlyArray<string>, added: Record.ReadonlyRecord<string, string> = {}) {
            const command = yield* Effect.fromResult(CommandLine.join(row.argv));
            return yield* run(
                [
                    'hyperfine',
                    '--shell=none',
                    '--style=none',
                    `--metrics=${METRICS[platform === 'darwin' ? 'darwin' : 'linux'].join(',')}`,
                    ...Record.toEntries(row.parameters ?? {}).flatMap(([key, values]) => ['--parameter-list', key, values.join(',')]),
                    ...flag('setup', row.setup),
                    ...flag('prepare', row.prepare),
                    ...flag('input', row.input),
                    `--command-name=${row.name}`,
                    '--export-json=-',
                    ...words,
                    command,
                ],
                { env: { ...fixed, ...row.variables, ...added }, extendEnv: false, cwd: scratch },
            );
        });
        const traced = Effect.fnUntraced(function* (row: Row) {
            const directory = join(scratch, 'oracle', slug(row.name));
            yield* fs.makeDirectory(directory, { recursive: true });
            const expansions = yield* Effect.forEach(expanded(row.parameters ?? {}), (values) => {
                const output = join(directory, `${slug(named(row.name, values))}.txt`);
                return hyperfine({ ...row, parameters: Record.map(values, (value) => [value] as const) }, ['--runs=1', `--output=${output}`]).pipe(
                    Effect.andThen(fs.readFileString(output)),
                    Effect.map((text) => ({ values, output: text })),
                );
            });
            yield* row.oracle(expansions, row.name);
            yield* Effect.forEach(
                mode === 'profile' && row.profile !== undefined ? expanded(row.parameters ?? {}) : [],
                (values) =>
                    fs
                        .makeDirectory(profiles, { recursive: true })
                        .pipe(Effect.andThen(hyperfine({ ...row, parameters: Record.map(values, (value) => [value] as const) }, ['--runs=1', `--output=${join(profiles, `${slug(named(row.name, values))}.txt`)}`], row.profile))),
                { discard: true },
            );
        });
        return {
            scratch,
            measure: Effect.fnUntraced(function* (rows: Array.NonEmptyReadonlyArray<Row>, subject: string) {
                yield* Effect.forEach(rows, traced, { discard: true });
                const rounds = yield* Effect.forEach(Array.range(1, plan.rounds), (round) =>
                    Effect.forEach(round % 2 === 1 ? rows : rows.toReversed(), (row) =>
                        hyperfine(row, [`--runs=${plan.timed ? row.runs : 1}`, `--warmup=${plan.warmup}`, '--output=null']).pipe(Effect.flatMap(({ stdout }) => Hyperfine.entries(stdout, row.name))),
                    ).pipe(Effect.map(Array.flatten)),
                );
                return yield* pooled(rounds, subject);
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandSession };
