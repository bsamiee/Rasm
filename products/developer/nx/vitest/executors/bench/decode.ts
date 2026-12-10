import { Suite } from '@rasm/nx/benchmark/suite';
import { Array, Function, Match, Record, Result, Schema, Struct } from 'effect';
import type { TestCase } from 'vitest/node';

// --- [MODELS] --------------------------------------------------------------------------

const Entry = Suite.fields.benchmarks.value;
const ExtraMeta = Entry.mapFields((fields) => ({ metrics: Schema.optionalKey(fields.metrics), digest: fields.digest, digests: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) }));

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
            Result.match(Schema.decodeUnknownResult(ExtraMeta)(testCase.meta()), {
                onFailure: (error) => failed(error.message),
                onSuccess: (meta) =>
                    Array.match(
                        testCase.benchmarks().flatMap((group) =>
                            group.tasks
                                .filter(({ fromStore }) => fromStore !== true)
                                .map((task) => {
                                    const digest = meta.digests?.[task.name] ?? meta.digest;
                                    return {
                                        name: artifactMode ? task.name : `${prefix} > ${group.name} > ${task.name}`,
                                        metrics: artifactMode
                                            ? {}
                                            : {
                                                  ...Record.mapKeys(
                                                      Record.filter(meta.metrics ?? {}, (_, key) => key.lastIndexOf('/') > 0 && key.slice(0, key.lastIndexOf('/')) === task.name),
                                                      (key) => key.slice(key.lastIndexOf('/') + 1),
                                                  ),
                                                  latency_ns: { samples: task.latency.samples?.map((ms) => ms * 1e6), unit: 'ns', polarity: 'lower', budget: 'latency' },
                                                  throughput_ops: { samples: task.throughput.samples, unit: 'ops/s', polarity: 'higher', budget: 'latency' },
                                              },
                                        ...(digest !== undefined && { digest }),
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
