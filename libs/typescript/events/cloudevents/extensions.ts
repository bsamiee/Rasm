import { DateTime, Option, Record, Result, Schema, type SchemaAST, Struct, pipe } from 'effect';
import { CloudEventError } from '#/error';
import { CloudEvent } from '#/event';

// --- [TYPES] ---------------------------------------------------------------------------

type ExtensionStruct = Schema.Struct<Schema.Struct.Fields>;

type SyncExtensionSpec<F extends Schema.Struct.Fields = Schema.Struct.Fields> = Schema.Struct<F> & {
    readonly DecodingServices: never;
    readonly EncodingServices: never;
};

type MergedFields<Specs extends readonly [ExtensionStruct, ...ExtensionStruct[]]> = Specs extends readonly [Schema.Struct<infer Only>]
    ? Only
    : Specs extends readonly [Schema.Struct<infer Head>, ...infer Tail extends readonly [ExtensionStruct, ...ExtensionStruct[]]]
      ? Struct.Simplify<Struct.Assign<Head, MergedFields<Tail>>>
      : never;

interface ComposeExtensions {
    <A extends Schema.Struct.Fields>(a: Schema.Struct<A>): Schema.Struct<A>;
    <const Specs extends readonly [ExtensionStruct, ExtensionStruct, ...ExtensionStruct[]]>(...specs: Specs): Schema.Struct<MergedFields<Specs>>;
}

// --- [MODELS] --------------------------------------------------------------------------

const DistributedTracing = Schema.Struct({
    traceparent: Schema.String.check(
        Schema.isPattern(/^(?!ff)[0-9a-f]{2}-(?!0{32})[0-9a-f]{32}-(?!0{16})[0-9a-f]{16}-[0-9a-f]{2}$/u, {
            title: 'Traceparent',
            expected: 'a valid W3C traceparent value',
        }),
    ),
    tracestate: Schema.optionalKey(CloudEvent.CeString),
});

const Partitioning = Schema.Struct({
    partitionkey: CloudEvent.CeNonEmptyString,
});

const Sequence = Schema.Struct({
    sequence: CloudEvent.CeNonEmptyString,
    sequencetype: Schema.optionalKey(CloudEvent.CeNonEmptyString),
});

const Sampling = Schema.Struct({
    sampledrate: CloudEvent.CeInt32.check(Schema.isGreaterThan(0)),
});

const Dataref = Schema.Struct({
    dataref: CloudEvent.CeUriReference,
});

const ExpiryTime = Schema.Struct({
    expirytime: CloudEvent.CeTimestamp,
});

const RecordedTime = Schema.Struct({
    recordedtime: CloudEvent.CeTimestamp,
});

const Correlation = Schema.Struct({
    correlationid: Schema.optionalKey(CloudEvent.CeNonEmptyString),
    causationid: Schema.optionalKey(CloudEvent.CeNonEmptyString),
}).check(
    Schema.isMinProperties(1, {
        expected: 'at least one of correlationid or causationid',
    }),
);

const Severity = Schema.Struct({
    severitynumber: CloudEvent.CeInt32.check(Schema.isGreaterThanOrEqualTo(0)),
    severitytext: Schema.optionalKey(CloudEvent.CeNonEmptyString),
});

const AuthContext = Schema.Struct({
    authtype: CloudEvent.CeNonEmptyString,
    authid: Schema.optionalKey(CloudEvent.CeNonEmptyString),
    authclaims: Schema.optionalKey(CloudEvent.CeString),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const compose: ComposeExtensions = (first: ExtensionStruct, ...rest: readonly ExtensionStruct[]) => rest.reduce((acc, spec) => acc.mapFields(Struct.assign(spec.fields)), first);

const read = <S extends SyncExtensionSpec>(spec: S, event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<S['Type'], CloudEventError> =>
    pipe(
        event.extensions,
        Record.filterMap((value, key) => (Object.hasOwn(spec.fields, key) ? Result.succeed(DateTime.isDateTime(value) ? DateTime.formatIso(value) : value) : Result.failVoid)),
        Schema.decodeResult(spec, options),
        Result.mapError((error) => CloudEventError.invalidAttribute(Struct.keys(spec.fields).join(','), error.message)(error)),
    );

const readOptional = <S extends SyncExtensionSpec>(spec: S, event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<Option.Option<S['Type']>, CloudEventError> =>
    Struct.keys(spec.fields).some((key) => Object.hasOwn(event.extensions, key)) ? Result.map(read(spec, event, options), Option.some) : Result.succeedNone;

const write =
    <S extends SyncExtensionSpec>(spec: S, values: S['Type'], options?: SchemaAST.ParseOptions) =>
    <T>(event: CloudEvent<T>): Result.Result<CloudEvent<T>, CloudEventError> =>
        pipe(
            Schema.encodeResult(spec, options)(values),
            Result.mapError((error) => CloudEventError.invalidAttribute(Struct.keys(spec.fields).join(','), error.message)(error)),
            Result.map(Record.filterMap((raw, key) => (raw === undefined ? Result.failVoid : Result.succeed(CloudEvent.isValidAttributeValue(raw) ? Result.succeed(raw) : Result.fail(CloudEventError.invalidAttribute(key, 'encoded extension value is not a valid CloudEvents attribute type')()))))),
            Result.flatMap(Result.all),
            Result.flatMap((additions) => event.withoutExtensions(Struct.keys(spec.fields)).withExtensions(additions)),
        );

const strip =
    <S extends ExtensionStruct>(spec: S) =>
    <T>(event: CloudEvent<T>): CloudEvent<T> =>
        event.withoutExtensions(Struct.keys(spec.fields));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Extensions = {
    DistributedTracing,
    Partitioning,
    Sequence,
    Sampling,
    Dataref,
    ExpiryTime,
    RecordedTime,
    Correlation,
    Severity,
    AuthContext,
    define: Schema.Struct,
    compose,
    read,
    readOptional,
    write,
    strip,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Extensions };
