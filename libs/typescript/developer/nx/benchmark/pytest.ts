import { Array, Effect, Filter, Predicate, Record, Result, Schema } from 'effect';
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

const finiteMetric = Filter.fromPredicate(Schema.is(Schema.Finite));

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
                                Result.map(finiteMetric(value), (numeric) => {
                                    const polarity = Suite.inferPolarity(metric);
                                    return { samples: Array.make(numeric), polarity, budget: numeric === 0 && polarity === 'lower' ? ('zero-tolerance' as const) : ('ceiling' as const) };
                                }),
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
