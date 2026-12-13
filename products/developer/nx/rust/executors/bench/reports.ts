import { dirname, join } from 'node:path';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, FileSystem, Record, Result, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Samples = Schema.NonEmptyArray(NonNegative);
const CriterionSample = Schema.fromJsonString(
    Schema.Struct({
        iters: Schema.NonEmptyArray(Schema.Int.check(Schema.isGreaterThan(0))),
        times: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThan(0))),
    }).check(Schema.makeFilter(({ iters, times }) => iters.length === times.length || 'Criterion iteration and measurement counts differ')),
);
const CriterionId = Schema.fromJsonString(Schema.Struct({ full_id: Schema.NonEmptyString }));
const NativeMetrics: Record.ReadonlyRecord<
    'alloc' | 'heap' | 'counters',
    Record.ReadonlyRecord<
        string,
        {
            readonly schema: typeof Samples | Schema.optionalKey<typeof Samples>;
            readonly budget: Suite['benchmarks'][number]['metrics'][string]['budget'];
            readonly unit?: string;
            readonly polarity?: Suite['benchmarks'][number]['metrics'][string]['polarity'];
        }
    >
> = {
    alloc: {
        alloc_count: { schema: Samples, budget: 'ceiling' },
        alloc_bytes: { schema: Samples, budget: 'ceiling', unit: 'bytes' },
        peak_bytes: { schema: Samples, budget: 'ceiling', unit: 'bytes' },
        curr_bytes: { schema: Samples, budget: 'zero-tolerance', unit: 'bytes' },
        realloc_count: { schema: Schema.optionalKey(Samples), budget: 'ceiling' },
        live_bytes: { schema: Schema.optionalKey(Samples), budget: 'zero-tolerance', unit: 'bytes' },
    },
    heap: {
        alloc_count: { schema: Samples, budget: 'ceiling' },
        alloc_bytes: { schema: Samples, budget: 'ceiling', unit: 'bytes' },
        peak_bytes: { schema: Samples, budget: 'ceiling', unit: 'bytes' },
        curr_bytes: { schema: Samples, budget: 'zero-tolerance', unit: 'bytes' },
    },
    counters: {
        instructions: { schema: Samples, budget: 'instructions' },
        cycles: { schema: Samples, budget: 'ceiling' },
        phys_footprint: { schema: Samples, budget: 'ceiling', unit: 'bytes' },
        p_instructions: { schema: Schema.optionalKey(Samples), budget: 'instructions' },
        p_cycles: { schema: Schema.optionalKey(Samples), budget: 'ceiling' },
        e_instructions: { schema: Schema.optionalKey(Samples), budget: 'instructions' },
        energy_nj: { schema: Schema.optionalKey(Samples), budget: 'ceiling', unit: 'nj' },
        p_core_ratio: { schema: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).pipe(Schema.NonEmptyArray, Schema.optionalKey), budget: 'latency', polarity: 'higher' },
    },
};
const NativeReports = Record.map(NativeMetrics, (metrics) => Schema.Struct({ name: Schema.NonEmptyString, digest: Schema.NonEmptyString, ...Record.map(metrics, Struct.get('schema')) }).pipe(Schema.NonEmptyArray, Schema.fromJsonString));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFile = <S extends Schema.Decoder<unknown, never>>(schema: S, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.flatMap((content) => Schema.decodeEffect(schema)(content).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reports = {
    criterion: Effect.fnUntraced(function* (directory: string) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* fs.glob('**/new/sample.json', { root: directory }).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: '**/new/sample.json' }, directory)));
        return yield* Effect.forEach(files.toSorted(), (file) =>
            Effect.all([decodeFile(CriterionSample, join(directory, file)), decodeFile(CriterionId, join(directory, dirname(file), 'benchmark.json'))]).pipe(
                Effect.flatMap(([{ iters, times }, { full_id }]) =>
                    Schema.decodeEffect(Samples)(Array.zipWith(times, iters, (time, iterations) => time / iterations)).pipe(
                        Effect.mapBoth({
                            onFailure: NxError.from({ _tag: 'Undecodable', files: [file] }, directory),
                            onSuccess: (samples): Suite['benchmarks'][number] => ({ name: full_id, metrics: { time: { samples, unit: 'ns', polarity: 'lower', budget: 'latency' } } }),
                        }),
                    ),
                ),
            ),
        );
    }),
    native: (mode: keyof typeof NativeMetrics, file: string) =>
        decodeFile(NativeReports[mode], file).pipe(
            Effect.map((rows): Suite['benchmarks'] =>
                rows.map(({ name, digest, ...values }) => ({
                    name,
                    digest,
                    metrics: Record.filterMap(NativeMetrics[mode], (options, key) =>
                        Record.get<string, typeof Samples.Type>(values, key).pipe(
                            Result.fromOption(() => undefined),
                            Result.map((samples) => ({ samples, polarity: options.polarity ?? 'lower', budget: options.budget, ...Struct.pick(options, ['unit']) })),
                        ),
                    ),
                })),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reports };
