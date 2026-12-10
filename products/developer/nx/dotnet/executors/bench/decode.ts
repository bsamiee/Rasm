import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Option, Predicate, Record, Result, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(
    Schema.Struct({
        HostEnvironmentInfo: Schema.Struct({
            HasAttachedDebugger: Schema.Boolean,
            Configuration: Schema.String,
            ProcessorName: Schema.optionalKey(Schema.String),
            PhysicalCoreCount: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.NullOr, Schema.optionalKey),
        }),
        Benchmarks: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['DisplayInfo', 'FullName'], Schema.NonEmptyString),
                Statistics: Schema.NullOr(Schema.Record(Schema.String, Schema.Unknown)),
                Measurements: Schema.Array(Schema.Struct({ IterationMode: Schema.String, IterationStage: Schema.String, Operations: Schema.Int, Nanoseconds: Schema.Finite })),
                Memory: Schema.optionalKey(Schema.Struct({ ...Struct.Record(['Gen0Collections', 'Gen1Collections', 'Gen2Collections'], Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))), TotalOperations: Schema.Int.check(Schema.isGreaterThan(0)), BytesAllocatedPerOperation: Schema.NullOr(Schema.Finite) })),
                Metrics: Schema.Array(Schema.Struct({ Value: Schema.Finite, Descriptor: Schema.Struct({ Id: Schema.NonEmptyString, Unit: Schema.NonEmptyString, TheGreaterTheBetter: Schema.Boolean }) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBdnFullJson = (reports: readonly { readonly file: string; readonly text: string; readonly framework?: string }[], options: { readonly ecosystem: string; readonly suiteName: string; readonly includeJob?: boolean; readonly expectedConfiguration?: string }): Effect.Effect<Suite, NxError> =>
    Effect.forEach(reports, ({ file, text, framework }) =>
        Schema.decodeEffect(Report)(text).pipe(
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)),
            Effect.filterOrFail(
                ({ HostEnvironmentInfo }) => {
                    const configuration = HostEnvironmentInfo.Configuration.toUpperCase();
                    return !HostEnvironmentInfo.HasAttachedDebugger && configuration !== 'DEBUG' && (configuration === 'RELEASE' || configuration === (options.expectedConfiguration ?? 'Release').toUpperCase());
                },
                () => NxError.of({ _tag: 'Refused', detail: `BenchmarkDotNet requires an optimized ${options.expectedConfiguration ?? 'Release'} run without an attached debugger` }, file),
            ),
            Effect.map(({ HostEnvironmentInfo: host, Benchmarks }) => ({
                host,
                benchmarks: Benchmarks.map(({ FullName, DisplayInfo, Statistics, Measurements, Memory, Metrics }) => {
                    const samples = Array.filterMap(Measurements, ({ IterationMode, IterationStage, Operations, Nanoseconds }) =>
                        IterationStage === 'Actual' && IterationMode === 'Workload' && Operations > 0 && Nanoseconds >= 0 && globalThis.Number.isFinite(Nanoseconds / Operations) ? Result.succeed(Nanoseconds / Operations) : Result.failVoid,
                    );
                    const name = [framework, options.includeJob === true ? DisplayInfo : FullName].filter((part) => part !== undefined).join(' :: ');
                    const memory = Option.map(Option.fromUndefinedOr(Memory), ({ BytesAllocatedPerOperation, TotalOperations, ...collections }) => ({
                        ...Option.match(Option.fromNullishOr(BytesAllocatedPerOperation), { onNone: Record.empty, onSome: (value) => ({ allocated_bytes: { ...scalar(value), unit: 'bytes' } }) }),
                        ...Record.mapEntries(collections, (value, key) => [key, scalar(value / TotalOperations)]),
                    })).pipe(Option.getOrElse(Record.empty));
                    const metrics = Record.fromIterableWith(Metrics, ({ Value, Descriptor: { Id, Unit, TheGreaterTheBetter } }) => [Id, { samples: Array.make(Value), unit: Unit, polarity: TheGreaterTheBetter ? 'higher' : 'lower', budget: !TheGreaterTheBetter && Value === 0 ? 'zero-tolerance' : 'ceiling' }] as const);
                    return Array.isReadonlyArrayNonEmpty(samples) && Statistics !== null ? { name, metrics: { wall_ns: { samples, unit: 'ns' }, ...memory, ...metrics } } : { name, metrics: {}, error: 'BenchmarkDotNet produced no successful Actual Workload measurements' };
                }),
            })),
        ),
    ).pipe(
        Effect.flatMap((decoded) => {
            const host = decoded[0]?.host;
            const benchmarks = decoded.flatMap(Struct.get('benchmarks'));
            return Schema.decodeEffect(Suite)({ ecosystem: options.ecosystem, suite: options.suiteName, host: { platform, arch, ...(host?.ProcessorName !== undefined && { cpuModel: host.ProcessorName }), ...(Predicate.isNotNullish(host?.PhysicalCoreCount) && { cpuCores: host.PhysicalCoreCount }) }, benchmarks }).pipe(
                Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [options.suiteName] }, options.suiteName)),
                Effect.filterOrFail(
                    () => new Set(benchmarks.map(Struct.get('name'))).size === benchmarks.length,
                    () => NxError.of({ _tag: 'Refused', detail: 'BenchmarkDotNet produced duplicate benchmark identities' }, options.suiteName),
                ),
            );
        }),
    );

const scalar = (value: number) => ({ samples: Array.make(value), budget: value === 0 ? 'zero-tolerance' : 'ceiling' }) as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBdnFullJson };
