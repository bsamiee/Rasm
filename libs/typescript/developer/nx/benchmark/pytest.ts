import { Array, Effect, Predicate, Record, Result, Schema } from 'effect';
import { Suite } from '#/benchmark/suite';
import { NxWorkspace } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const PytestBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        benchmarks: Schema.NonEmptyArray(
            Schema.Struct({
                name: Schema.NonEmptyString,
                fullname: Schema.optionalKey(Schema.NonEmptyString),
                stats: Schema.Struct({ data: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))) }),
                extra_info: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Pytest = {
    entries: (text: string, subject: string) =>
        NxWorkspace.decode(
            PytestBenchmarkJson,
            subject,
        )(text).pipe(
            Effect.flatMap(({ benchmarks }) =>
                NxWorkspace.decode(
                    Suite.fields.benchmarks,
                    subject,
                )(
                    benchmarks.map(({ name, fullname, stats: { data }, extra_info = {} }) => ({
                        name: fullname ?? name,
                        metrics: {
                            ...Record.filterMap(extra_info, (value, metric) =>
                                Schema.is(Schema.Finite)(value) ? Result.succeed({ samples: Array.make(value), polarity: Suite.inferPolarity(metric), budget: value === 0 && Suite.inferPolarity(metric) === 'lower' ? ('zero-tolerance' as const) : ('ceiling' as const) }) : Result.failVoid,
                            ),
                            wall_ns: { samples: Array.map(data, (seconds) => seconds * 1e9), unit: 'ns', polarity: 'lower' as const, budget: 'latency' as const },
                        },
                        ...(Predicate.isString(extra_info['digest']) && { digest: extra_info['digest'] }),
                    })),
                ),
            ),
        ),
    decode: (text: string, suite: string, subject: string) => Pytest.entries(text, subject).pipe(Effect.map((benchmarks) => new Suite({ ecosystem: 'python', suite, benchmarks }))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pytest };
