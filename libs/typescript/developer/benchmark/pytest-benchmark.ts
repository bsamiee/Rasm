import { Array, Filter, Match, Order, Predicate, Record, Result, Schema, SchemaGetter, Struct } from 'effect';
import { Suite } from '#/suite';

// --- [TYPES] ---------------------------------------------------------------------------

const MachineInfo = Schema.Struct({
    ...Struct.Record(['python_implementation', 'python_implementation_version'] as const, Schema.NonEmptyString),
    python_build: Schema.Tuple([Schema.String, Schema.String]),
    python_compiler: Schema.String,
    cpu: Schema.optionalKey(Schema.Struct({ flags: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
});

const Case = Schema.Struct({ name: Schema.NonEmptyString, fullname: Schema.optionalKey(Schema.NonEmptyString), stats: Schema.Struct({ data: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))) }), extra_info: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const Report = Schema.Struct({ version: Schema.optionalKey(Schema.NonEmptyString), machine_info: Schema.optionalKey(MachineInfo), benchmarks: Schema.NonEmptyArray(Case) });

const toMeasurement = ({ benchmarks, machine_info: machine, version }: typeof Report.Type): (typeof Suite.Measurement)['Encoded'] => ({
    ...(machine !== undefined && {
        host: { toolchain: [machine.python_implementation, machine.python_implementation_version, ...machine.python_build, machine.python_compiler, ...Array.fromNullishOr(version)].join('-'), ...(machine.cpu?.flags !== undefined && { isaFeatures: machine.cpu.flags.toSorted(Order.String).join(' ') }) },
    }),
    benchmarks: benchmarks.map(({ name, fullname = name, stats: { data }, extra_info: extra = {} }) => ({
        name: fullname,
        metrics: { ...Record.filterMap(extra, (value, metric) => Result.map(filterFinite(value), (counted) => ({ samples: [counted] as const, budget: budgetOf(metric) }))), wall_ns: { samples: Array.map(data, (seconds) => seconds * 1e9), unit: 'ns' } },
        ...(Predicate.isString(extra['digest']) && { digest: extra['digest'] }),
    })),
});

const PytestBenchmark = Schema.fromJsonString(Report).pipe(Schema.decodeTo(Suite.Measurement, { decode: SchemaGetter.transform(toMeasurement), encode: SchemaGetter.forbidden(() => 'a measurement keeps no pytest-benchmark report') }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const filterFinite = Filter.fromPredicate(Schema.is(Schema.Finite));

const budgetOf = Match.type<string>().pipe(
    Match.when('instructions', () => 'instructions' as const),
    Match.when(
        (metric) => /(?:^|_)(?:leaked_objects|live_bytes|retain_release_delta)$/v.test(metric),
        () => 'zero-tolerance' as const,
    ),
    Match.orElse(() => 'ceiling' as const),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PytestBenchmark };
