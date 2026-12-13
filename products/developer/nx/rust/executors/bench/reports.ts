import { dirname, join } from 'node:path';
import type { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, FileSystem, Option, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const P_CORE_FLOOR = 0.95;
const CALLGRIND_CASE = /^case_(?<index>\d+)$/u;

// --- [MODELS] --------------------------------------------------------------------------

type Metric = Suite['benchmarks'][number]['metrics'][string];
type Rule = { readonly budget: Metric['budget']; readonly unit?: string; readonly pooled?: Metric['budget'] };

const Samples = Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)));
const CriterionSample = Schema.fromJsonString(
    Schema.Struct({
        iters: Schema.NonEmptyArray(Schema.Int.check(Schema.isGreaterThan(0))),
        times: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThan(0))),
    }).check(Schema.makeFilter(({ iters, times }) => iters.length === times.length || 'Criterion iteration and measurement counts differ')),
);
const CriterionId = Schema.fromJsonString(Schema.Struct({ full_id: Schema.NonEmptyString }));
const CallgrindSummary = Schema.fromJsonString(
    Schema.Struct({
        id: Schema.String.check(Schema.isPattern(CALLGRIND_CASE)),
        profiles: Schema.Array(Schema.Struct({ tool: Schema.String, data: Schema.Struct({ total: Schema.Struct({ metrics: Schema.Struct({ Ir: Schema.Struct({ values: Schema.Struct({ new: Schema.Finite }) }) }) }) }) })),
    }),
);
const NativeMetrics: Record.ReadonlyRecord<'alloc' | 'counters', Record.ReadonlyRecord<string, Rule>> = {
    alloc: {
        alloc_count: { budget: 'ceiling', pooled: 'latency' },
        alloc_bytes: { budget: 'ceiling', unit: 'bytes', pooled: 'latency' },
        realloc_count: { budget: 'ceiling', pooled: 'latency' },
        peak_bytes: { budget: 'ceiling', unit: 'bytes', pooled: 'latency' },
        curr_bytes: { budget: 'zero-tolerance', unit: 'bytes' },
    },
    counters: {
        instructions: { budget: 'instructions' },
        cycles: { budget: 'latency' },
        p_instructions: { budget: 'latency' },
        p_cycles: { budget: 'latency' },
        energy_nj: { budget: 'latency', unit: 'nJ' },
        cache_misses: { budget: 'latency' },
        branch_misses: { budget: 'latency' },
    },
};
const NativeRows = Record.map(NativeMetrics, (metrics) =>
    Schema.Struct({ name: Schema.NonEmptyString, digest: Schema.NonEmptyString, threads: Schema.Literals(['one', 'pool']), ...Record.map(metrics, () => Schema.optionalKey(Samples)) }).pipe(Schema.NonEmptyArray, Schema.fromJsonString),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFile = <S extends Schema.Decoder<unknown, never>>(schema: S, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.flatMap((content) => Schema.decodeEffect(schema)(content).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [file] }, file)))));

const glob = (pattern: string, directory: string) =>
    FileSystem.FileSystem.use((fs) => fs.glob(pattern, { root: directory })).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: pattern }, directory)),
        Effect.map((files) => files.toSorted().map((file) => join(directory, file))),
    );

const coreRatio = (cycles: Array.NonEmptyReadonlyArray<number>, pCycles: Array.NonEmptyReadonlyArray<number>) => Array.zipWith(pCycles, cycles, (performance, all) => performance / all);

const migrated = ({ threads, ratio }: { readonly threads: 'one' | 'pool'; readonly ratio: Option.Option<ReadonlyArray<number>> }) => threads === 'one' && Option.exists(ratio, Array.some((share) => share < P_CORE_FLOOR));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reports = {
    criterion: (directory: string) =>
        glob('**/new/sample.json', directory).pipe(
            Effect.flatMap((files) =>
                Effect.forEach(files, (file) =>
                    Effect.all([decodeFile(CriterionSample, file), decodeFile(CriterionId, join(dirname(file), 'benchmark.json'))]).pipe(
                        Effect.flatMap(([{ iters, times }, { full_id }]) =>
                            Schema.decodeEffect(Samples)(Array.zipWith(times, iters, (time, iterations) => time / iterations)).pipe(
                                Effect.mapBoth({
                                    onFailure: NxError.from({ _tag: 'Undecodable', files: [file] }, directory),
                                    onSuccess: (samples): Suite['benchmarks'][number] => ({ name: full_id, metrics: { time: { samples, unit: 'ns', polarity: 'lower', budget: 'latency' } } }),
                                }),
                            ),
                        ),
                    ),
                ),
            ),
        ),
    callgrind: (directory: string, ids: ReadonlyArray<string>) =>
        glob('**/summary.json', directory).pipe(
            Effect.flatMap((files) =>
                Effect.forEach(files, (file) =>
                    decodeFile(CallgrindSummary, file).pipe(
                        Effect.flatMap(({ id, profiles }) =>
                            Effect.all([
                                Effect.fromOption(Array.get(ids, globalThis.Number(CALLGRIND_CASE.exec(id)?.groups?.['index'])), () => NxError.of({ _tag: 'Missing', expected: `timing case at ${id}` }, file)),
                                Effect.fromOption(Array.findFirst(profiles, ({ tool }) => tool === 'Callgrind'), () => NxError.of({ _tag: 'Missing', expected: 'Callgrind profile' }, file)),
                            ]),
                        ),
                        Effect.map(([name, { data }]): Suite['benchmarks'][number] => ({ name, metrics: { instructions: { samples: [data.total.metrics.Ir.values.new], polarity: 'lower', budget: 'instructions' } } })),
                    ),
                ),
            ),
        ),
    native: (mode: keyof typeof NativeMetrics, file: string) =>
        decodeFile(NativeRows[mode], file).pipe(
            Effect.map(Array.map(({ name, digest, threads, ...values }) => {
                const series = (key: string) => Record.get<string, typeof Samples.Type>(values, key);
                return { name, digest, threads, series, ratio: Option.zipWith(series('cycles'), series('p_cycles'), coreRatio) };
            })),
            Effect.flatMap((rows) =>
                Array.match(rows.filter(migrated), {
                    onEmpty: () => Effect.succeed(rows),
                    onNonEmpty: (low) => Effect.fail(NxError.of({ _tag: 'Refused', detail: `P-core residency below ${P_CORE_FLOOR}; counter measurements are invalid`, findings: low.map(Struct.get('name')) }, file)),
                }),
            ),
            Effect.map(Array.map(({ name, digest, threads, series, ratio }): Suite['benchmarks'][number] => ({
                name,
                digest,
                metrics: {
                    ...Record.filterMap(NativeMetrics[mode], (rule, key) =>
                        series(key).pipe(
                            Result.fromOption(() => undefined),
                            Result.map((samples): Metric => ({ samples, polarity: 'lower', budget: threads === 'pool' ? (rule.pooled ?? rule.budget) : rule.budget, ...Struct.pick(rule, ['unit']) })),
                        ),
                    ),
                    ...Option.match(ratio, { onNone: () => ({}), onSome: (samples) => ({ p_core_ratio: { samples, polarity: 'higher', budget: 'latency' } satisfies Metric }) }),
                },
            }))),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reports };
