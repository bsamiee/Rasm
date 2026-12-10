import { arch, platform } from 'node:process';
import { Array, Effect, Predicate, Record, Result, Schema } from 'effect';
import { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';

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
        ).check(Schema.makeFilter((entries) => new Set(entries.map(({ fullname, name }) => fullname ?? name)).size === entries.length || 'Duplicate benchmark names')),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Pytest = {
    entries: (text: string, subject: string) =>
        Schema.decodeEffect(PytestBenchmarkJson)(text).pipe(
            Effect.flatMap(({ benchmarks }) =>
                Schema.decodeEffect(Suite.fields.benchmarks)(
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
            Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)),
        ),
    decode: (text: string, suite: string, subject: string) => Pytest.entries(text, subject).pipe(Effect.map((benchmarks) => new Suite({ ecosystem: 'python', suite, host: { platform, arch }, benchmarks }))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pytest };
