import { ATTR_CLOUDEVENTS_EVENT_ID, ATTR_CLOUDEVENTS_EVENT_SOURCE, ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION, ATTR_CLOUDEVENTS_EVENT_SUBJECT, ATTR_CLOUDEVENTS_EVENT_TYPE } from '@opentelemetry/semantic-conventions/incubating';
import { ByteSize, Context, DateTime, Effect, Function, Match, Number, Option, Predicate, Record, References, Result, Schema, SchemaIssue, SchemaTransformation, Struct, Tracer, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Headers, HttpTraceContext } from 'effect/http';
import { MIMEType } from 'whatwg-mimetype';
import { CloudEventError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const URIC = String.raw`[\w!$&'\(\)*+,\-.\/:;=?@~]`;
const ESCAPED = String.raw`%[\dA-Fa-f]{2}`;
const PCHAR = String.raw`(?:[${URIC}--[\/?]]|${ESCAPED})`;
const SEGMENTS = `(?:/${PCHAR}*)*`;
const QUERY = `(?:${URIC}|${ESCAPED})`;
const URI_REFERENCE = new RegExp(
    String.raw`^(?:(?<scheme>[A-Za-z][\d+\-.A-Za-z]*):)?(?://(?:(?:[${URIC}--[\/?@]]|${ESCAPED})*@)?(?:\[(?:[\d.:A-Fa-f]+|[Vv][\dA-Fa-f]+\.[${URIC}--[\/?@]]+)\]|(?:[${URIC}--[\/:?@]]|${ESCAPED})*)(?::\d*)?${SEGMENTS}|/(?:${PCHAR}+${SEGMENTS})?|(?<=:)${PCHAR}+${SEGMENTS}|(?<!:)(?:[${URIC}--[\/:?]]|${ESCAPED})+${SEGMENTS})?(?:\?${QUERY}*)?(?:#${QUERY}*)?$`,
    'v',
);
const TIMESTAMP = /^(?<date>\d{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01]))T(?:[01]\d|2[0-3]):[0-5]\d:(?:[0-5]\d|(?<leap>60))(?:\.\d+)?(?:Z|[+\-](?:[01]\d|2[0-3]):[0-5]\d)$/v;
const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });

// --- [MODELS] --------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);
const Text = Schema.String.check(Schema.isPattern(/^[^\p{Cc}\p{Cs}\p{Noncharacter_Code_Point}]*$/v, { expected: 'CloudEvents String without control characters, surrogates, or noncharacters' }));
const NonEmptyString = Text.check(Schema.isNonEmpty());
const Integer = Schema.Finite.check(Schema.isInt32());
const UriReference = Schema.String.check(Schema.isNonEmpty(), Schema.isPattern(URI_REFERENCE, { expected: 'RFC 3986 URI-reference' }));
const Uri = Schema.String.check(Schema.makeFilter((value) => URI_REFERENCE.exec(value)?.groups?.['scheme'] !== undefined, { expected: 'RFC 3986 absolute URI' }));
const Timestamp = Schema.Union([
    Schema.DateTimeUtc,
    Schema.String.pipe(
        Schema.decodeTo(
            Schema.DateTimeUtc,
            SchemaTransformation.transformEffect({
                decode: (text, options) =>
                    Option.fromUndefinedOr(TIMESTAMP.exec(text)?.groups).pipe(
                        Option.filter(({ date = '' }) => Option.exists(DateTime.make(date), (day) => DateTime.formatIsoDateUtc(day) === date)),
                        Option.flatMap(({ leap }) =>
                            DateTime.make(text.replace(':60', ':59')).pipe(
                                Option.filter((instant) => leap === undefined || (DateTime.getPartUtc(instant, 'hour') === 23 && DateTime.getPartUtc(instant, 'minute') === 59)),
                                Option.map(DateTime.add({ seconds: UndefinedOr.match(leap, { onUndefined: () => 0, onDefined: () => 1 }) })),
                            ),
                        ),
                        Effect.fromOption(() => new SchemaIssue.InvalidValue({ expected: 'RFC 3339 timestamp' }, text, options)),
                    ),
                encode: Function.flow(DateTime.formatIso, Effect.succeed),
            }),
        ),
    ),
]);
const AttributeValue = Schema.Union([Schema.Boolean, Integer, Text, Schema.Uint8Array, Schema.DateTimeUtc]);
const attributes = {
    specversion: Schema.tag('1.0'),
    id: NonEmptyString,
    source: UriReference,
    type: NonEmptyString,
    datacontenttype: Schema.optionalKey(Text.check(Schema.makeFilter((value) => Predicate.isNotNull(MIMEType.parse(value)), { expected: 'RFC 2046 media type' }))),
    dataschema: Schema.optionalKey(Uri),
    subject: Schema.optionalKey(NonEmptyString),
    time: Schema.optionalKey(Timestamp),
};
const attributeKeys = Struct.keys(attributes);
const AttributeName = Schema.String.check(Schema.isPattern(/^[\da-z]+$/v), Schema.makeFilter(Schema.Literals(['data', ...attributeKeys]).pipe(Schema.is, Predicate.not), { expected: 'extension attribute name' }));
const decodeJson = Schema.decodeResult(JsonText);
const encodeJson = Schema.encodeUnknownResult(JsonText);
const malformedData = CloudEventError.from({ _tag: 'Malformed' }, 'data');
const decodeString = Schema.decodeUnknownResult(Schema.String);
const isNonEmptyString = Schema.is(NonEmptyString);
const decodeText = (bytes: Uint8Array) => Result.try({ try: () => decoder.decode(bytes), catch: malformedData });
const decodeJsonBytes = (bytes: Uint8Array) => Result.flatMap(decodeText(bytes), (text) => Result.mapError(decodeJson(text), malformedData));
const decodeData = { Unspecified: (bytes: Uint8Array) => Result.orElse(decodeJsonBytes(bytes), () => Result.succeed(bytes)), Json: decodeJsonBytes, Text: decodeText, Protobuf: Result.succeed<Uint8Array>, Binary: Result.succeed<Uint8Array> };
const MediaType = Schema.Literals(Struct.keys(decodeData));
const wireSize = Match.type<unknown>().pipe(
    Match.when(Predicate.isUint8Array, (bytes) => bytes.byteLength),
    Match.when(Predicate.isString, (text) => encoder.encode(text).byteLength),
    Match.when(DateTime.isDateTime, (instant) => DateTime.formatIso(instant).length),
    Match.orElse((value) => Result.match(encodeJson(value), { onFailure: () => 0, onSuccess: (json) => encoder.encode(json).byteLength })),
);

class CloudEvent<T = unknown> extends Schema.Class<CloudEvent, { readonly brand: unique symbol }>('CloudEvent')({
    ...attributes,
    extensions: Schema.Record(Schema.String, AttributeValue)
        .check(Schema.isPropertyNames(AttributeName))
        .pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    data: Schema.Option(Schema.Unknown).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
}) {
    declare readonly data: Option.Option<T>;

    // --- [SCHEMAS]

    static readonly String = Text;
    static readonly NonEmptyString = NonEmptyString;
    static readonly Integer = Integer;
    static readonly Uri = Uri;
    static readonly UriReference = UriReference;
    static readonly Timestamp = Timestamp;
    static readonly AttributeName = AttributeName;
    static readonly RecommendedAttributeName = AttributeName.check(Schema.isPattern(/^[a-z]/v), Schema.isMaxLength(20));
    static readonly AttributeValue = AttributeValue;
    static readonly JsonText = JsonText;
    static readonly encodeAttributes = Schema.encodeResult(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Integer, Text, Schema.Uint8ArrayFromBase64, Schema.DateTimeUtcFromString])));

    // --- [MEDIA_TYPES]

    static readonly MediaType = Object.assign(MediaType, {
        of: (contentType: string | undefined): typeof MediaType.Type =>
            Option.fromUndefinedOr(contentType).pipe(
                Option.flatMapNullishOr((text) => MIMEType.parse(text)),
                Option.flatMap((type) =>
                    Record.findFirst({ Json: type.essence === 'application/json' || type.essence === 'text/json' || type.subtype.endsWith('+json'), Protobuf: type.essence === 'application/protobuf' || type.subtype.endsWith('+protobuf'), Text: type.type === 'text' || type.isXML() }, Function.identity),
                ),
                Option.match({ onNone: () => (contentType === undefined ? ('Unspecified' as const) : ('Binary' as const)), onSome: ([tag]) => tag }),
            ),
    });

    static readonly decodeData = (bytes: Uint8Array, mediaType: typeof MediaType.Type): Result.Result<unknown, CloudEventError> => decodeData[mediaType](bytes);

    // --- [CONSTRUCTORS]

    static readonly #decode = Schema.decodeUnknownResult(CloudEvent);

    static readonly of = <D>(fields: ConstructorParameters<typeof CloudEvent>[0] & { readonly data?: Option.Option<D> }): Result.Result<CloudEvent<D>, CloudEventError> => Result.try({ try: () => new CloudEvent<D>(fields), catch: CloudEventError.from({ _tag: 'Malformed' }, CloudEvent.identifier) });

    static readonly fromAttributes = (record: Record.ReadonlyRecord<string, unknown>, data: Option.Option<unknown>): Result.Result<CloudEvent, Schema.SchemaError> => {
        const present = Record.filter(record, Predicate.isNotNullish);
        return CloudEvent.#decode({ ...Struct.pick(present, attributeKeys), extensions: Struct.omit(present, attributeKeys), data });
    };

    static readonly create = Effect.fnUntraced(function* <D>(fields: Omit<ConstructorParameters<typeof CloudEvent>[0], 'id'> & { readonly id?: string | undefined; readonly data?: Option.Option<D> }) {
        const id = fields.id ?? (yield* SecureRandom.SecureRandom.use((random) => random.uuidV7()));
        const time = fields.time ?? (yield* DateTime.now);
        return yield* Effect.fromResult(CloudEvent.of<D>({ ...fields, id, time }));
    });

    // --- [ATTRIBUTES]

    get attributes(): Record.ReadonlyRecord<string, CloudEvent['extensions'][string]> {
        return Function.pipe(this, (event: CloudEvent) => ({ ...Struct.pick(event, attributeKeys), ...event.extensions }));
    }

    get mediaType(): typeof MediaType.Type {
        return CloudEvent.MediaType.of(this.datacontenttype);
    }

    get body(): Result.Result<Option.Option<{ readonly bytes: Uint8Array; readonly contentType: string | undefined }>, CloudEventError> {
        const { datacontenttype, mediaType } = this;
        return Result.transposeMapOption(this.data, (value: unknown) =>
            Match.value({ data: value, mediaType }).pipe(
                Match.when({ data: Predicate.isUint8Array }, ({ data }) => Result.succeed({ bytes: data, contentType: datacontenttype ?? 'application/octet-stream' })),
                Match.when({ mediaType: Match.is('Json', 'Unspecified') }, ({ data }) => Result.map(encodeJson(data), (json) => ({ bytes: encoder.encode(json), contentType: datacontenttype ?? 'application/json' }))),
                Match.orElse(({ data }) => Result.map(decodeString(data), (text) => ({ bytes: encoder.encode(text), contentType: datacontenttype }))),
                Result.mapError(malformedData),
            ),
        );
    }

    get estimatedWireSize(): ByteSize.ByteSize {
        return ByteSize.bytes(Number.sumAll([...Record.collect(this.attributes, (name, value) => name.length + wireSize(value)), ...Option.toArray(this.data).map(wireSize)]));
    }

    get withinRecommendedWireSize(): boolean {
        return ByteSize.isLessThanOrEqualTo(this.estimatedWireSize, ByteSize.kibibytes(64));
    }

    // --- [TRANSITIONS]

    with<D = T>(patch: Partial<ConstructorParameters<typeof CloudEvent>[0]> & { readonly data?: Option.Option<D> }): Result.Result<CloudEvent<D>, CloudEventError> {
        return CloudEvent.of<D>({ ...this, ...patch });
    }

    // --- [TELEMETRY]

    static readonly CurrentTraceState = Context.Reference<Option.Option<string>>('@rasm/cloudevents/event/CurrentTraceState', { defaultValue: Option.none });

    get spanAttributes(): Record.ReadonlyRecord<string, string> {
        return { [ATTR_CLOUDEVENTS_EVENT_ID]: this.id, [ATTR_CLOUDEVENTS_EVENT_SOURCE]: this.source, [ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION]: this.specversion, [ATTR_CLOUDEVENTS_EVENT_TYPE]: this.type, ...Record.getSomes({ [ATTR_CLOUDEVENTS_EVENT_SUBJECT]: Option.fromUndefinedOr(this.subject) }) };
    }

    get traceContext() {
        const { traceparent, tracestate, baggage } = this.extensions;
        const text = (value: unknown) =>
            Option.liftPredicate(value, Predicate.isString).pipe(
                Option.map((content) => content.trim()),
                Option.filter(Predicate.isTruthy),
            );
        return { parent: text(traceparent).pipe(Option.flatMap((header) => HttpTraceContext.w3c(Headers.fromInput({ traceparent: header })))), traceState: text(tracestate), baggage: text(baggage).pipe(Option.match({ onNone: HttpTraceContext.CurrentBaggage.defaultValue, onSome: HttpTraceContext.baggageFromHeader })) };
    }

    get spanLink(): Option.Option<Tracer.SpanLink> {
        return Option.map(this.traceContext.parent, (span) => ({ span, attributes: this.spanAttributes }));
    }

    injectTraceContext(): Effect.Effect<CloudEvent<T>> {
        return Effect.gen({ self: this }, function* () {
            const [enabled, disabled, span, traceState, baggage] = yield* Effect.all([References.TracerEnabled, Tracer.DisablePropagation, Effect.option(Effect.currentParentSpan), CloudEvent.CurrentTraceState, HttpTraceContext.CurrentBaggage]);
            const traceparent = span.pipe(
                Option.filter((current) => enabled && !disabled && !Context.get(current.annotations, Tracer.DisablePropagation)),
                Option.map((current) => `00-${current.traceId.padStart(32, '0')}-${current.spanId.padStart(16, '0')}-${current.sampled ? '01' : '00'}`),
            );
            const extensions = Record.getSomes({
                traceparent,
                tracestate: traceparent.pipe(
                    Option.flatMap(() => traceState),
                    Option.map((text) => text.trim()),
                    Option.filter(isNonEmptyString),
                ),
                baggage: Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), (header) => !disabled && header.length > 0),
            });
            return yield* this.with({ extensions: { ...this.extensions, ...extensions } }).pipe(Effect.fromResult, Effect.orDie);
        });
    }

    withSpan<A, E, R>(name: string, effect: Effect.Effect<A, E, R>, options?: Tracer.SpanOptions) {
        const { parent, traceState, baggage } = this.traceContext;
        const explicit = options?.parent !== undefined || options?.root === true;
        const links = options?.links ?? [];
        const known = [...Option.toArray(Option.fromUndefinedOr(options?.parent)), ...links.map(Struct.get('span'))];
        const linked = Option.filter(parent, (span) => explicit && !known.some((other) => other.traceId === span.traceId && other.spanId === span.spanId));
        return effect.pipe(
            Option.isSome(traceState) || (!explicit && Option.isSome(parent)) ? Effect.provideService(CloudEvent.CurrentTraceState, traceState) : Function.identity,
            baggage.size > 0 ? Effect.provideService(HttpTraceContext.CurrentBaggage, baggage) : Function.identity,
            Effect.withSpan(name, {
                ...options,
                attributes: { ...this.spanAttributes, ...options?.attributes },
                ...Record.getSomes({ parent: explicit ? Option.none() : parent }),
                links: [
                    ...links,
                    ...linked.pipe(
                        Option.map((span) => ({ span, attributes: {} })),
                        Option.toArray,
                    ),
                ],
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvent };
