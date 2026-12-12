import { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Function, Match, Result, Schema, Struct } from 'effect';
import type { TestCase } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Entry = Suite.fields.benchmarks.value;
const Meta = Schema.Struct({ benchmarks: Schema.optionalKey(Schema.Record(Schema.String, Entry.mapFields(Struct.pick(['metrics', 'digest'])))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBenchmarks = (testCase: TestCase, artifactMode: boolean): Suite['benchmarks'] => {
    const prefix = `${testCase.module.relativeModuleId} > ${testCase.fullName}`;
    const failed = (error: string) => [{ name: prefix, metrics: {}, error }];
    return Match.value(testCase.result()).pipe(
        Match.withReturnType<Suite['benchmarks']>(),
        Match.when({ state: 'failed' }, ({ errors }) => failed(errors.map(Struct.get('message')).join('; ') || 'benchmark failed')),
        Match.when({ state: 'skipped' }, ({ note }) => [{ name: prefix, metrics: {}, skipped: true, ...(note !== undefined && { skipReason: note }) }]),
        Match.when({ state: 'pending' }, () => failed('benchmark did not finish')),
        Match.orElse(() =>
            Result.match(Schema.decodeUnknownResult(Meta)(testCase.meta()), {
                onFailure: (error) => failed(error.message),
                onSuccess: (meta) =>
                    Array.match(
                        testCase.benchmarks().flatMap((group) =>
                            group.tasks
                                .filter(({ fromStore }) => fromStore !== true)
                                .map((task) => {
                                    const reported = meta.benchmarks?.[task.name];
                                    return {
                                        name: artifactMode ? task.name : `${prefix} > ${group.name} > ${task.name}`,
                                        metrics: artifactMode
                                            ? {}
                                            : {
                                                  ...reported?.metrics,
                                                  latency_ns: { samples: task.latency.samples?.map((ms) => ms * 1e6), unit: 'ns', polarity: 'lower', budget: 'latency' },
                                                  throughput_ops: { samples: task.throughput.samples, unit: 'ops/s', polarity: 'higher', budget: 'latency' },
                                              },
                                        ...(reported?.digest !== undefined && { digest: reported.digest }),
                                    };
                                }),
                        ),
                        {
                            onEmpty: () => failed('benchmark returned no measured tasks'),
                            onNonEmpty: (entries) =>
                                entries.map((entry) =>
                                    Result.match(Schema.decodeResult(Entry)(entry), {
                                        onFailure: (error) => ({ name: entry.name, metrics: {}, error: error.message }),
                                        onSuccess: Function.identity,
                                    }),
                                ),
                        },
                    ),
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeBenchmarks };
