import { arch, platform } from 'node:process';
import { Array, Effect, Filter, Order, Predicate, Record, Result, Schema } from 'effect';
import { Suite } from '#/benchmark/suite';
import { NxWorkspace } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const PytestBenchmarkJson = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.optionalKey(Schema.NonEmptyString),
        machine_info: Schema.optionalKey(
            Schema.Struct({
                python_build: Schema.Tuple([Schema.String, Schema.String]),
                python_compiler: Schema.String,
                python_implementation: Schema.NonEmptyString,
                python_implementation_version: Schema.NonEmptyString,
                cpu: Schema.optionalKey(Schema.Struct({ flags: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
            }),
        ),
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
    decode: (text: string, suite: string, subject: string) =>
        NxWorkspace.decode(
            PytestBenchmarkJson,
            subject,
        )(text).pipe(
            Effect.flatMap(({ benchmarks, machine_info, version }) =>
                NxWorkspace.decode(
                    Suite,
                    subject,
                )({
                    ecosystem: 'python',
                    suite,
                    ...(machine_info !== undefined && {
                        host: {
                            platform,
                            arch,
                            toolchain: [machine_info.python_implementation, machine_info.python_implementation_version, ...machine_info.python_build, machine_info.python_compiler, ...Array.fromNullishOr(version)].join('-'),
                            ...(machine_info.cpu?.flags !== undefined && { isaFeatures: machine_info.cpu.flags.toSorted(Order.String).join(' ') }),
                        },
                    }),
                    benchmarks: benchmarks.map(({ name, fullname, stats: { data }, extra_info = {} }) => ({
                        name: fullname ?? name,
                        metrics: {
                            ...Record.filterMap(extra_info, (value, metric) =>
                                Result.map(finiteMetric(value), (numeric) => {
                                    const polarity = Suite.inferPolarity(metric);
                                    return { samples: Array.make(numeric), polarity, budget: /(?:^|_)(?:live_bytes|leaked_objects|retain_release_delta)$/u.test(metric) ? ('zero-tolerance' as const) : ('ceiling' as const), sampling: 'sampled' as const };
                                }),
                            ),
                            wall_ns: { samples: Array.map(data, (seconds) => seconds * 1e9), unit: 'ns', polarity: 'lower' as const, budget: 'latency' as const },
                        },
                        ...(Predicate.isString(extra_info['digest']) && { digest: extra_info['digest'] }),
                    })),
                }),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pytest };
