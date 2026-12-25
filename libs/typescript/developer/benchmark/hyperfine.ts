import { platform } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Record, Result, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { BenchmarkError } from '#/errors';
import { Suite } from '#/suite';

// --- [VALUES] --------------------------------------------------------------------------

const METRICS = {
    time_wall_clock: { name: 'wall_ns', scale: 1e9, series: { unit: 'ns', budget: 'latency' } },
    time_cpu: { name: 'cpu_ns', scale: 1e9, series: { unit: 'ns', budget: 'latency', sampling: 'context' } },
    memory_peak_resident: { name: 'resident_peak_bytes', scale: 1, series: { unit: 'bytes', budget: 'ceiling' } },
    instructions: { name: 'instructions', scale: 1, series: { budget: 'instructions' } },
    cpu_cycles: { name: 'cycles', scale: 1, series: { budget: 'latency', sampling: 'context' } },
    cache_misses: { name: 'cache_misses', scale: 1, series: { budget: 'ceiling', sampling: 'context' }, hosts: ['linux'] },
    branch_misses: { name: 'branch_misses', scale: 1, series: { budget: 'ceiling', sampling: 'context' }, hosts: ['linux'] },
} as const;
const SELECTED = Record.keys(Record.filter(METRICS, (row) => !('hosts' in row) || row.hosts.some((host) => host === platform))).join(',');

// --- [TYPES] ---------------------------------------------------------------------------

const Measurement = Schema.Struct({ exit_code: Schema.NullOr(Schema.Int), ...Record.map(METRICS, () => Schema.optionalKey(Schema.Struct({ value: Schema.Finite }))) });
const ResultRow = Schema.Struct({ command: Schema.NonEmptyString, name: Schema.optionalKey(Schema.NonEmptyString), measurements: Schema.NonEmptyArray(Measurement) });
const Export = Schema.fromJsonString(Schema.Struct({ schema_version: Schema.Literal(2), results: Schema.NonEmptyArray(ResultRow) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const Hyperfine = {
    measure: Effect.fnUntraced(function* (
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
    ) {
        const line = yield* Effect.fromResult(CommandLine.join(command));
        const supplied = Record.toEntries<string, number | string | undefined>(flags).flatMap(([flag, value]) => Array.fromNullishOr(value).map((given) => `--${flag}=${given}`));
        const { stdout } = yield* run(['hyperfine', '--style=none', `--metrics=${SELECTED}`, '--export-json=-', `--command-name=${name}`, ...supplied, line], { cwd, env, extendEnv: false });
        const { results } = yield* BenchmarkError.decode(Export, name)(stdout);
        const benchmarks = results.map(({ command: invoked, name: label = invoked, measurements }) => {
            const [series, incomplete] = Array.partition(Record.toEntries(METRICS), ([key, metric]) => {
                const samples = measurements.flatMap((row) => Array.fromNullishOr(row[key]?.value).map((value) => value * metric.scale));
                return Array.isReadonlyArrayNonEmpty(samples) && samples.length === measurements.length ? Result.succeed([metric.name, { ...metric.series, samples, rounds: Array.map(samples, (value) => [value] as const) }] as const) : Result.fail(samples.length === 0 ? undefined : `${key} is missing from some runs`);
            });
            const findings = [...measurements.flatMap(({ exit_code }, index) => (exit_code === 0 ? [] : [`run ${index + 1} exited with ${exit_code ?? 'a signal'}`])), ...incomplete.filter((finding) => finding !== undefined)];
            return { name: label, metrics: Record.fromEntries(series), ...(findings.length > 0 && { error: findings.join('; ') }) };
        });
        return yield* BenchmarkError.decode(Suite.fields.benchmarks, name)(benchmarks);
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hyperfine };
