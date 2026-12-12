import { platform } from 'node:os';
import { execPath } from 'node:process';
import type { NxJsonConfiguration, ProjectGraph } from '@nx/devkit';
import { ProfileReport } from '@rasm/nx/benchmark/profile';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { TaskSpan } from '@rasm/nx/benchmark/trace';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Number, Option, Path, Record, Schema, Struct } from 'effect';
import { ChildProcess, CommandLine } from 'effect/process';
import { benchmarkDigest } from '#/nx/digest';
import { nativeProfile } from '#/nx/native-profile';
import { WorkspaceEnv } from '#/nx/workspace-env';

// --- [TYPES] ---------------------------------------------------------------------------

type MetricSeries = (typeof Suite.Encoded)['benchmarks'][number]['metrics'][string];

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const TimeValue = Schema.Struct({ value: NonNegative, unit: Schema.Literal('second') });
const MemoryValue = Schema.Struct({ value: NonNegative, unit: Schema.Literal('byte') });
const CounterValue = Schema.Struct({ value: Schema.Natural, unit: Schema.optionalKey(Schema.Literal('count')) });

const OptionalMetrics = {
    time_cpu: { schema: TimeValue, name: 'cpu_time', unit: 's', budget: 'latency' },
    time_user: { schema: TimeValue, name: 'user_cpu', unit: 's', budget: 'latency' },
    time_system: { schema: TimeValue, name: 'system_cpu', unit: 's', budget: 'latency' },
    memory_peak_resident: { schema: MemoryValue, name: 'peak_rss', unit: 'bytes', budget: 'ceiling' },
    instructions: { schema: CounterValue, name: 'instructions', unit: 'count', budget: 'instructions' },
    cpu_cycles: { schema: CounterValue, name: 'cpu_cycles', unit: 'count', budget: 'latency' },
    cache_references: { schema: CounterValue, name: 'cache_references', unit: 'count', budget: 'latency' },
    cache_misses: { schema: CounterValue, name: 'cache_misses', unit: 'count', budget: 'latency' },
    branch_misses: { schema: CounterValue, name: 'branch_misses', unit: 'count', budget: 'latency' },
} as const;

const MetricFields = {
    time_wall_clock: TimeValue,
    ...Record.map(OptionalMetrics, ({ schema }) => Schema.optionalKey(schema)),
};

const Summary = Schema.Struct({
    unit: Schema.optionalKey(Schema.Literals(['second', 'byte', 'count'])),
    count: Schema.Int.check(Schema.isGreaterThan(0)),
    mean: NonNegative,
    stddev: Schema.NullOr(NonNegative),
    median: NonNegative,
    min: NonNegative,
    max: NonNegative,
}).check(Schema.makeFilter(({ count, stddev, min, median, max }) => Number.between(median, { minimum: min, maximum: max }) && (count === 1) === (stddev === null), { expected: 'ordered quantiles and single-run null standard deviation' }));

class Measurement extends Schema.Opaque<Measurement>()(
    Schema.Struct({
        ...MetricFields,
        exit_code: Schema.Int,
    }),
) {}

const HyperfineResult = Schema.Struct({
    command: Schema.NonEmptyString,
    measurements: Schema.NonEmptyArray(Measurement),
    summary: Schema.Struct({
        time_wall_clock: Summary,
        ...Record.map(OptionalMetrics, () => Schema.optionalKey(Summary)),
    }),
}).check(
    Schema.makeFilter(
        ({ measurements, summary }) =>
            Struct.keys(MetricFields).every((metric) => {
                const collected = measurements.flatMap((row) => Array.fromNullishOr(row[metric]));
                const aggregate = summary[metric];
                return aggregate === undefined ? collected.length === 0 : collected.length === measurements.length && aggregate.count === collected.length && collected.every(({ unit, value }) => unit === aggregate.unit && Number.between(value, { minimum: aggregate.min, maximum: aggregate.max }));
            }),
        { expected: 'complete per-run series with matching units, count and bounds for each summarized metric' },
    ),
);

const HyperfineJson = Schema.fromJsonString(
    Schema.Struct({
        schema_version: Schema.Literal(2),
        metadata: Schema.Struct({
            hyperfine_version: Schema.NonEmptyString,
            start_time: Schema.NonEmptyString,
            platform: Schema.Struct({ os: Schema.NonEmptyString, architecture: Schema.NonEmptyString }),
        }),
        primary_metric: Schema.Literal('time_wall_clock'),
        results: Schema.Tuple([HyperfineResult]),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractValues = (measurements: Array.NonEmptyReadonlyArray<Measurement>, pick: (row: Measurement) => { readonly value: number } | undefined): Option.Option<Array.NonEmptyReadonlyArray<number>> =>
    Array.match(
        measurements.flatMap((row) => Array.fromNullishOr(pick(row)).map(Struct.get('value'))),
        { onEmpty: Option.none, onNonEmpty: Option.some },
    );

const hyperfine = Effect.fnUntraced(function* <E = never, R = never>(spec: {
    readonly args: readonly string[];
    readonly runs: { readonly warmup: number; readonly minRuns: number };
    readonly variables?: Record.ReadonlyRecord<string, string>;
    readonly prepared?: string;
    readonly traced?: { readonly graph: ProjectGraph; readonly nxJson: NxJsonConfiguration };
    readonly profileDir?: string;
    readonly label?: string;
    readonly verify?: (stdout: string) => Effect.Effect<string, NxError>;
    readonly beforeDiagnostic?: (variables: Record.ReadonlyRecord<string, string>) => Effect.Effect<void, E, R>;
    readonly afterDiagnostic?: Effect.Effect<void, E, R>;
}) {
    const fs = yield* FileSystem.FileSystem;
    const path = yield* Path.Path;
    const work = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-' });
    const perf = path.join(work, 'perf');
    const events = path.join(work, 'trace.json');
    const exported = path.join(work, 'hyperfine.json');
    const command = [execPath, WorkspaceEnv.nx, ...spec.args] as const;
    const runEnv = WorkspaceEnv.clean(spec.variables);
    const label = spec.label ?? spec.args.join(' ');
    const commandText = yield* Effect.fromResult(CommandLine.join(command, { format: platform() === 'win32' ? 'windows' : 'posix' }));
    yield* run(
        [
            'hyperfine',
            '--style=none',
            '-N',
            '--output=pipe',
            '--metrics',
            'time_wall_clock,time_user,time_system,memory_peak_resident,instructions',
            '--warmup',
            `${spec.runs.warmup}`,
            spec.runs.minRuns === 1 ? '--runs' : '--min-runs',
            `${spec.runs.minRuns}`,
            '--export-json',
            exported,
            ...Array.fromNullishOr(spec.prepared).flatMap((script) => ['--prepare', script]),
            commandText,
        ],
        { env: runEnv, extendEnv: false },
    );
    const [decoded] = (yield* fs.readFileString(exported).pipe(Effect.flatMap(Schema.decodeEffect(HyperfineJson, { onExcessProperty: 'error' })))).results;
    const failedCodes = decoded.measurements.filter(({ exit_code }) => exit_code !== 0);
    yield* Array.match(failedCodes, {
        onEmpty: () => Option.none(),
        onNonEmpty: (failed) => Option.some(NxError.of({ _tag: 'Refused', detail: 'hyperfine recorded non-zero exit status', findings: Array.map(failed, ({ exit_code }) => `exit_code=${exit_code}`) }, label)),
    }).pipe(Effect.transposeOption);
    if (decoded.measurements.length < spec.runs.minRuns) {
        return yield* NxError.of({ _tag: 'Mismatch', field: 'hyperfine sample count', expected: `${spec.runs.minRuns} or more`, actual: `${decoded.measurements.length}` }, label);
    }
    const priorNodeOptions = Option.getOrUndefined(Record.get(runEnv, 'NODE_OPTIONS'));
    const profileEnv =
        spec.profileDir === undefined
            ? {}
            : {
                  NODE_OPTIONS: [priorNodeOptions, '--cpu-prof', `--cpu-prof-dir=${spec.profileDir}`].filter((part) => part !== undefined && part !== '').join(' '),
              };
    yield* Option.fromUndefinedOr(spec.prepared).pipe(
        Option.map((script) => run([script], { env: runEnv, extendEnv: false, shell: true })),
        Effect.transposeOption,
    );
    const diagnosticVariables = {
        ...spec.variables,
        ...profileEnv,
        NX_PERF_LOGGING: perf,
        ...(spec.traced !== undefined && { NX_PROFILE: events }),
    };
    yield* spec.beforeDiagnostic?.(diagnosticVariables) ?? Effect.void;
    const diagnosticEnv = WorkspaceEnv.clean(diagnosticVariables);
    const diagnostic = yield* spec.profileDir !== undefined && platform() === 'darwin'
        ? nativeProfile(ChildProcess.make(command[0], command.slice(1), { env: diagnosticEnv, extendEnv: false }), {
              directory: spec.profileDir,
              label,
              ...(diagnosticEnv['NX_DAEMON'] === 'true' && diagnosticEnv['NX_WORKSPACE_DATA_DIRECTORY'] !== undefined && { daemonData: diagnosticEnv['NX_WORKSPACE_DATA_DIRECTORY'] }),
          })
        : run(command, { env: diagnosticEnv, extendEnv: false });
    const verifiedDigest = spec.verify === undefined ? benchmarkDigest(diagnostic.stdout) : yield* spec.verify(diagnostic.stdout);
    yield* spec.afterDiagnostic ?? Effect.void;
    const profiles = yield* ProfileReport.read(perf).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Refused', detail: 'Nx performance diagnostic emitted no process profiles', findings: [perf] }, label)));
    const analysis = yield* Option.fromUndefinedOr(spec.traced).pipe(
        Option.map(({ graph, nxJson }) =>
            TaskSpan.read(events, { graph, nxJson, excludeTaskDependencies: spec.args.includes('--exclude-task-dependencies') }).pipe(
                Effect.filterOrFail(Option.isSome, () => NxError.of({ _tag: 'Refused', detail: 'Nx task trace emitted no analyzable task spans', findings: [events] }, label)),
                Effect.map(Struct.get('value')),
            ),
        ),
        Effect.transposeOption,
    );
    return {
        measurements: decoded.measurements,
        summary: decoded.summary,
        wallClockSamples: Array.map(decoded.measurements, ({ time_wall_clock }) => time_wall_clock.value),
        instructionSamples: extractValues(decoded.measurements, ({ instructions }) => instructions),
        peakRssSamples: extractValues(decoded.measurements, ({ memory_peak_resident }) => memory_peak_resident),
        profileRoles: Array.dedupe(profiles.map(Struct.get('role'))),
        timingsMs: ProfileReport.aggregate(profiles),
        trace: analysis,
        digest: verifiedDigest,
    };
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Hyperfine = {
    run: hyperfine,
    metrics: ({ measurements, wallClockSamples }: Effect.Success<ReturnType<typeof hyperfine>>, extra: Record.ReadonlyRecord<string, MetricSeries> = {}): Record.ReadonlyRecord<string, MetricSeries> => ({
        wall_clock: { samples: wallClockSamples, unit: 's', budget: 'latency' },
        ...Record.fromEntries(
            Record.toEntries(OptionalMetrics).flatMap(([metric, { name, unit, budget }]) =>
                extractValues(measurements, (row) => row[metric]).pipe(
                    Option.map((samples) => [name, { samples, unit, budget }] as const),
                    Option.toArray,
                ),
            ),
        ),
        ...extra,
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hyperfine };
