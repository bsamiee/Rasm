import { arch, platform } from 'node:process';
import { Array, Effect, Filter, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { BenchmarkError } from '#/errors';
import { Suite } from '#/suite';

// --- [MODELS] --------------------------------------------------------------------------

const MachineInfo = Schema.Struct({
    ...Struct.Record(['python_implementation', 'python_implementation_version'] as const, Schema.NonEmptyString),
    python_build: Schema.Tuple([Schema.String, Schema.String]),
    python_compiler: Schema.String,
    cpu: Schema.optionalKey(Schema.Struct({ flags: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
});
const BenchmarkItem = Schema.Struct({ name: Schema.NonEmptyString, fullname: Schema.optionalKey(Schema.NonEmptyString), stats: Schema.Struct({ data: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))) }), extra_info: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const PytestBenchmarkJson = Schema.fromJsonString(Schema.Struct({ version: Schema.optionalKey(Schema.NonEmptyString), machine_info: Schema.optionalKey(MachineInfo), benchmarks: Schema.NonEmptyArray(BenchmarkItem) }));
const finiteMetric = Filter.fromPredicate(Schema.is(Schema.Finite));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pytest = {
    decode: (text: string, suite: string, subject: string) =>
        BenchmarkError.decode(
            PytestBenchmarkJson,
            subject,
        )(text).pipe(
            Effect.flatMap(({ benchmarks, machine_info, version }) =>
                BenchmarkError.decode(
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
                                Result.map(finiteMetric(value), (numeric) => ({ samples: Array.make(numeric), polarity: Suite.inferPolarity(metric), budget: /(?:^|_)(?:leaked_objects|live_bytes|retain_release_delta)$/v.test(metric) ? ('zero-tolerance' as const) : ('ceiling' as const), sampling: 'sampled' as const })),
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
