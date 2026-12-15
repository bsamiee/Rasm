import { platform } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Record, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { BenchmarkError } from '#/errors';
import { Suite } from '#/suite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const METRICS = {
    time_wall_clock: { name: 'wall_ns', scale: 1e9, series: { unit: 'ns', budget: 'latency' } },
    time_cpu: { name: 'cpu_ns', scale: 1e9, series: { unit: 'ns', budget: 'latency' } },
    memory_peak_resident: { name: 'resident_peak_bytes', scale: 1, series: { unit: 'bytes', budget: 'ceiling' } },
    instructions: { name: 'instructions', scale: 1, series: { budget: 'instructions' } },
    cpu_cycles: { name: 'cycles', scale: 1, series: { budget: 'latency' } },
    cache_misses: { name: 'cache_misses', scale: 1, series: { budget: 'ceiling' }, hosts: ['linux'] },
    branch_misses: { name: 'branch_misses', scale: 1, series: { budget: 'ceiling' }, hosts: ['linux'] },
} as const;
const SELECTED = Record.keys(Record.filter(METRICS, (row) => !('hosts' in row) || row.hosts.some((host) => host === platform))).join(',');

// --- [MODELS] --------------------------------------------------------------------------

const Measurement = Schema.Struct({ exit_code: Schema.NullOr(Schema.Int), ...Record.map(METRICS, () => Schema.optionalKey(Schema.Struct({ value: Schema.Finite }))) });
const ResultRow = Schema.Struct({ command: Schema.NonEmptyString, name: Schema.optionalKey(Schema.NonEmptyString), measurements: Schema.NonEmptyArray(Measurement) });
const Export = Schema.fromJsonString(Schema.Struct({ schema_version: Schema.Literal(2), results: Schema.NonEmptyArray(ResultRow) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Hyperfine = {
    measure: (
        command: readonly [string, ...string[]],
        {
            name,
            cwd,
            env,
            ...flags
        }: {
            readonly name: string;
            readonly cwd: string;
            readonly env: Record.ReadonlyRecord<string, string | undefined>;
            readonly runs: number;
            readonly warmup?: number | undefined;
            readonly setup?: string | undefined;
            readonly prepare?: string | undefined;
            readonly input?: string | undefined;
            readonly output?: string | undefined;
        },
    ) =>
        Effect.fromResult(CommandLine.join(command)).pipe(
            Effect.flatMap((line) =>
                run(['hyperfine', '--style=none', `--metrics=${SELECTED}`, '--export-json=-', `--command-name=${name}`, ...Record.toEntries<string, number | string | undefined>(flags).flatMap(([flag, value]) => Array.fromNullishOr(value).map((given) => `--${flag}=${given}`)), line], { cwd, env, extendEnv: false }),
            ),
            Effect.flatMap(({ stdout }) =>
                BenchmarkError.decode(
                    Export,
                    name,
                )(stdout).pipe(
                    Effect.flatMap(({ results }) =>
                        BenchmarkError.decode(
                            Suite.fields.benchmarks,
                            name,
                        )(
                            results.map(({ command: invoked, name: label = invoked, measurements }) => {
                                const series = Record.map(METRICS, ({ scale }, key) => measurements.flatMap((row) => Array.fromNullishOr(row[key]?.value).map((value) => value * scale)));
                                const findings = [
                                    ...measurements.flatMap(({ exit_code }, index) => (exit_code === 0 ? [] : [`run ${index + 1} exited with ${exit_code ?? 'a signal'}`])),
                                    ...Record.keys(Record.filter(series, ({ length }) => length > 0 && length < measurements.length)).map((key) => `${key} is missing from some runs`),
                                ];
                                const metrics = Record.fromEntries(
                                    Record.toEntries(series).flatMap(([key, samples]) => (Array.isReadonlyArrayNonEmpty(samples) && samples.length === measurements.length ? [[METRICS[key].name, { ...METRICS[key].series, samples, rounds: Array.map(samples, (value) => [value] as const) }] as const] : [])),
                                );
                                return { name: label, metrics, ...(findings.length > 0 && { error: findings.join('; ') }) };
                            }),
                        ),
                    ),
                ),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hyperfine };
