import { Data, Option, Record, Result, Schema, Struct } from 'effect';
import { Headers, HttpTraceContext } from 'effect/http';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields = Schema.Struct<Schema.Struct.Fields> & { readonly Encoded: CloudEvent['extensions']; readonly DecodingServices: never; readonly EncodingServices: never };

class Extension<S extends Fields = Fields> extends Data.Class<{ readonly schema: S }> {
    static readonly AuthContext = new Extension({ schema: Schema.Struct({ authtype: CloudEvent.NonEmptyString, authid: Schema.optionalKey(CloudEvent.NonEmptyString), authclaims: Schema.optionalKey(CloudEvent.String) }) });
    static readonly BusinessActivityMonitoring = new Extension({ schema: Schema.Struct({ ...Struct.Record(['bamtxid', 'bampid', 'bamptxid', 'bamptxsid'], CloudEvent.NonEmptyString), bamptxsstatus: Schema.optionalKey(CloudEvent.NonEmptyString), bamptxcompleted: Schema.optionalKey(CloudEvent.Boolean) }) });
    static readonly Correlation = new Extension({ schema: Schema.Struct(Struct.Record(['correlationid', 'causationid'], Schema.optionalKey(CloudEvent.NonEmptyString))).check(Schema.isMinProperties(1)) });
    static readonly DataClassification = new Extension({ schema: Schema.Struct({ dataclassification: CloudEvent.NonEmptyString, ...Struct.Record(['dataregulation', 'datacategory'], Schema.optionalKey(CloudEvent.NonEmptyString)) }) });
    static readonly Dataref = new Extension({ schema: Schema.Struct({ dataref: CloudEvent.UriReference }) });

    static readonly Deprecation = new Extension({
        schema: Schema.Struct({ deprecated: CloudEvent.Boolean.check(Schema.makeFilter((deprecated) => deprecated, { expected: 'true' })), ...Struct.Record(['deprecationfrom', 'deprecationsunset'], Schema.optionalKey(CloudEvent.Timestamp)), deprecationmigration: Schema.optionalKey(CloudEvent.Uri) }),
    });

    static readonly Descriptor = new Extension({ schema: Schema.Struct({ describedby: CloudEvent.Uri.check(Schema.isPattern(/^https?:\/\/[^#\/?][^#]*$/iv, { expected: 'absolute HTTP(S) URI without a fragment' })) }) });
    static readonly DistributedTracing = new Extension({ schema: Schema.Struct({ traceparent: Schema.String.check(Schema.makeFilter((traceparent) => Option.isSome(HttpTraceContext.w3c(Headers.fromInput({ traceparent }))), { expected: 'W3C traceparent' })), tracestate: Schema.optionalKey(CloudEvent.String) }) });
    static readonly ExpiryTime = new Extension({ schema: Schema.Struct({ expirytime: CloudEvent.Timestamp }) });
    static readonly OpcUa = new Extension({ schema: Schema.Struct(Struct.Record(['opcuametadatamajorversion', 'opcuametadataminorversion', 'opcuastatus'], Schema.optionalKey(CloudEvent.Integer))) });
    static readonly Partitioning = new Extension({ schema: Schema.Struct({ partitionkey: CloudEvent.NonEmptyString }) });
    static readonly RecordedTime = new Extension({ schema: Schema.Struct({ recordedtime: CloudEvent.Timestamp }) });
    static readonly SampledRate = new Extension({ schema: Schema.Struct({ sampledrate: CloudEvent.Integer.check(Schema.isGreaterThan(0)) }) });
    static readonly Sequence = new Extension({ schema: Schema.Struct({ sequence: CloudEvent.NonEmptyString, sequencetype: Schema.optionalKey(CloudEvent.NonEmptyString) }) });
    static readonly Severity = new Extension({ schema: Schema.Struct({ severitynumber: CloudEvent.Integer.check(Schema.isGreaterThanOrEqualTo(0)), severitytext: Schema.optionalKey(CloudEvent.NonEmptyString) }) });
    static readonly Verifiability = new Extension({ schema: Schema.Struct({ dssematerial: CloudEvent.Binary }) });

    readonly #names = Struct.keys(this.schema.fields);
    readonly #malformed = CloudEventError.from({ _tag: 'Malformed' }, this.#names.join(','));
    readonly #decode = Schema.decodeResult(this.schema);
    readonly #encode = Schema.encodeResult(this.schema);

    read(event: CloudEvent): Result.Result<Option.Option<S['Type']>, CloudEventError> {
        return this.#names.some((name) => Record.has(event.extensions, name)) ? Result.mapBoth(this.#decode(event.extensions), { onSuccess: Option.some, onFailure: this.#malformed }) : Result.succeedNone;
    }

    write(values: S['Type']): <T>(event: CloudEvent<T>) => Result.Result<CloudEvent<T>, CloudEventError> {
        const encoded = Result.mapError(this.#encode(values), this.#malformed);
        return (event) => Result.flatMap(encoded, (attributes) => event.with({ extensions: { ...Struct.omit(event.extensions, this.#names), ...attributes } }));
    }

    omit<T>(event: CloudEvent<T>): Result.Result<CloudEvent<T>, CloudEventError> {
        return event.with({ extensions: Struct.omit(event.extensions, this.#names) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Extension };
