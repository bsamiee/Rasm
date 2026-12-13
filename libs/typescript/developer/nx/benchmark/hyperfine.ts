import { Array, Effect, Record, Schema } from 'effect';
import { Suite } from '#/benchmark/suite';
import { NxWorkspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const METRICS = {
    time_wall_clock: { name: 'wall_ns', scale: 1e9, series: { unit: 'ns', budget: 'latency' } },
    time_cpu: { name: 'cpu_ns', scale: 1e9, series: { unit: 'ns', budget: 'latency' } },
    memory_peak_resident: { name: 'resident_peak_bytes', scale: 1, series: { unit: 'bytes', budget: 'ceiling' } },
    instructions: { name: 'instructions', scale: 1, series: { budget: 'instructions' } },
    cpu_cycles: { name: 'cycles', scale: 1, series: { budget: 'latency' } },
    cache_misses: { name: 'cache_misses', scale: 1, series: { budget: 'ceiling' } },
    branch_misses: { name: 'branch_misses', scale: 1, series: { budget: 'ceiling' } },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Export = Schema.fromJsonString(
    Schema.Struct({
        schema_version: Schema.Literal(2),
        results: Schema.NonEmptyArray(
            Schema.Struct({
                command: Schema.NonEmptyString,
                name: Schema.optionalKey(Schema.NonEmptyString),
                measurements: Schema.NonEmptyArray(Schema.Struct({ exit_code: Schema.NullOr(Schema.Int), ...Record.map(METRICS, () => Schema.optionalKey(Schema.Struct({ value: Schema.Finite }))) })),
            }),
        ),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Hyperfine = {
    entries: (text: string, subject: string) =>
        NxWorkspace.decode(
            Export,
            subject,
        )(text).pipe(
            Effect.flatMap(({ results }) =>
                NxWorkspace.decode(
                    Suite.fields.benchmarks,
                    subject,
                )(
                    results.map(({ command, name = command, measurements }) => {
                        const series = Record.map(METRICS, ({ scale }, key) => measurements.flatMap((row) => Array.fromNullishOr(row[key]?.value).map((value) => value * scale)));
                        const findings = [
                            ...measurements.flatMap(({ exit_code }, index) => (exit_code === 0 ? [] : [`run ${index + 1} exited with ${exit_code ?? 'a signal'}`])),
                            ...Record.keys(Record.filter(series, ({ length }) => length > 0 && length < measurements.length)).map((key) => `${key} is missing from some runs`),
                        ];
                        return {
                            name,
                            metrics: Record.fromEntries(
                                Record.toEntries(series).flatMap(([key, samples]) => (Array.isReadonlyArrayNonEmpty(samples) && samples.length === measurements.length ? [[METRICS[key].name, { ...METRICS[key].series, samples, rounds: Array.map(samples, (value) => [value] as const) }] as const] : [])),
                            ),
                            ...(findings.length > 0 && { error: findings.join('; ') }),
                        };
                    }),
                ),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hyperfine };
