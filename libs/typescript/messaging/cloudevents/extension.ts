import { Data, Option, Record, Result, Schema, Struct } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';

// --- [MODELS] --------------------------------------------------------------------------

class Extension<
    S extends Schema.Struct<Schema.Struct.Fields> & { readonly Encoded: CloudEvent['extensions']; readonly DecodingServices: never; readonly EncodingServices: never } = Schema.Struct<Schema.Struct.Fields> & {
        readonly Encoded: CloudEvent['extensions'];
        readonly DecodingServices: never;
        readonly EncodingServices: never;
    },
> extends Data.Class<{ readonly schema: S }> {
    // --- [SPECIFICATIONS]

    static readonly DistributedTracing = new Extension({
        schema: Schema.Struct({
            traceparent: Schema.String.check(Schema.makeFilter((traceparent) => Option.isSome(HttpTraceContext.w3c(Headers.fromInput({ traceparent }))), { expected: 'W3C traceparent' })),
            tracestate: Schema.optionalKey(CloudEvent.String),
        }),
    });
    static readonly Partitioning = new Extension({ schema: Schema.Struct({ partitionkey: CloudEvent.NonEmptyString }) });
    static readonly Sequence = new Extension({ schema: Schema.Struct({ sequence: CloudEvent.NonEmptyString, sequencetype: Schema.optionalKey(CloudEvent.NonEmptyString) }) });
    static readonly Sampling = new Extension({ schema: Schema.Struct({ sampledrate: CloudEvent.Integer.check(Schema.isGreaterThan(0)) }) });
    static readonly Dataref = new Extension({ schema: Schema.Struct({ dataref: CloudEvent.UriReference }) });
    static readonly ExpiryTime = new Extension({ schema: Schema.Struct({ expirytime: CloudEvent.Timestamp }) });
    static readonly RecordedTime = new Extension({ schema: Schema.Struct({ recordedtime: CloudEvent.Timestamp }) });
    static readonly Correlation = new Extension({ schema: Schema.Struct({ correlationid: Schema.optionalKey(CloudEvent.NonEmptyString), causationid: Schema.optionalKey(CloudEvent.NonEmptyString) }).check(Schema.isMinProperties(1)) });
    static readonly Severity = new Extension({ schema: Schema.Struct({ severitynumber: CloudEvent.Integer.check(Schema.isGreaterThanOrEqualTo(0)), severitytext: Schema.optionalKey(CloudEvent.NonEmptyString) }) });
    static readonly AuthContext = new Extension({ schema: Schema.Struct({ authtype: CloudEvent.NonEmptyString, authid: Schema.optionalKey(CloudEvent.NonEmptyString), authclaims: Schema.optionalKey(CloudEvent.String) }) });

    // --- [OPERATIONS]

    read(event: CloudEvent): Result.Result<S['Type'], CloudEventError> {
        return Result.mapError(Schema.decodeResult(this.schema)(event.extensions), CloudEventError.from({ _tag: 'Malformed' }, Struct.keys(this.schema.fields).join(',')));
    }

    readOptional(event: CloudEvent): Result.Result<Option.Option<S['Type']>, CloudEventError> {
        return Struct.keys(this.schema.fields).some((key) => Record.has(event.extensions, key)) ? Result.map(this.read(event), Option.some) : Result.succeedNone;
    }

    encode(values: unknown): Result.Result<CloudEvent['extensions'], CloudEventError> {
        return Result.mapError(Schema.encodeUnknownResult(this.schema)(values), CloudEventError.from({ _tag: 'Malformed' }, Struct.keys(this.schema.fields).join(',')));
    }

    write(values: S['Type']): <T>(event: CloudEvent<T>) => Result.Result<CloudEvent<T>, CloudEventError> {
        return (event) => Result.flatMap(this.encode(values), (additions) => event.with({ extensions: { ...Struct.omit(event.extensions, Struct.keys(this.schema.fields)), ...additions } }));
    }

    strip<T>(event: CloudEvent<T>): Result.Result<CloudEvent<T>, CloudEventError> {
        return event.with({ extensions: Struct.omit(event.extensions, Struct.keys(this.schema.fields)) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Extension };
