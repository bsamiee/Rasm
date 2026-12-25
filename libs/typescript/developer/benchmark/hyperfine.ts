import { platform } from 'node:process';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Record, Result, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { BenchmarkError } from '#/errors';
import type { Suite } from '#/suite';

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

const decodeExport = Schema.decodeEffect(Export);

const hyperfine = Effect.fnUntraced(function* (
    command: readonly [string, ...string[]],
    {
        name,
        cwd,
        env,
        extendEnv = env === undefined,
        setup,
        prepare,
        ...flags
    }: {
        readonly name: string;
        readonly runs: number;
        readonly cwd?: string;
        readonly env?: Record.ReadonlyRecord<string, string | undefined>;
        readonly extendEnv?: boolean;
        readonly warmup?: number;
        readonly setup?: readonly [string, ...string[]] | undefined;
        readonly prepare?: readonly [string, ...string[]] | undefined;
        readonly input?: string;
        readonly output?: string;
    },
) {
    const [line, ...steps] = yield* Effect.fromResult(Result.all([CommandLine.join(command), ...Record.toEntries({ setup, prepare }).flatMap(([flag, words]) => Array.fromNullishOr(words).map((held) => Result.map(CommandLine.join(held), (text) => `--${flag}=${text}`)))]));
    const { stdout } = yield* runProcess(['hyperfine', '--style=none', `--metrics=${SELECTED}`, '--export-json=-', `--command-name=${name}`, ...Object.entries(flags).map(([flag, value]) => `--${flag}=${value}`), ...steps, line], { ...(cwd !== undefined && { cwd }), ...(env !== undefined && { env }), extendEnv });
    const { results } = yield* decodeExport(stdout).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Undecodable' }, name)));
    return results.map(({ command: invoked, name: label = invoked, measurements }): (typeof Suite.Case)['Encoded'] => {
        const [series, incomplete] = Array.partition(Record.toEntries(METRICS), ([key, metric]) => {
            const rounds = measurements.flatMap((row) => Array.fromNullishOr(row[key]?.value).map((value) => [value * metric.scale] as const));
            return Array.isReadonlyArrayNonEmpty(rounds) && rounds.length === measurements.length ? Result.succeed([metric.name, { ...metric.series, rounds }] as const) : Result.fail(rounds.length === 0 ? [] : [`${key} is missing from some runs`]);
        });
        const findings = [...measurements.flatMap(({ exit_code }, index) => (exit_code === 0 ? [] : [`run ${index + 1} exited with ${exit_code ?? 'a signal'}`])), ...incomplete.flat()];
        return { name: label, metrics: Record.fromEntries(series), ...(findings.length > 0 && { error: findings.join('; ') }) };
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hyperfine };
