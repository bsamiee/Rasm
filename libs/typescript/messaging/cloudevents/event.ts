import { ATTR_CLOUDEVENTS_EVENT_ID, ATTR_CLOUDEVENTS_EVENT_SOURCE, ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION, ATTR_CLOUDEVENTS_EVENT_SUBJECT, ATTR_CLOUDEVENTS_EVENT_TYPE } from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Context, Data, DateTime, Effect, flow, Function, Match, Number, Option, Predicate, Record, References, Result, Schema, SchemaIssue, SchemaTransformation, Struct, Tracer } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { Headers, HttpTraceContext } from 'effect/http';
import { NetAddress } from 'effect/net';
import { MIMEType } from 'whatwg-mimetype';
import { CloudEventError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const URIC = String.raw`[\w!$&'\(\)*+,\-.\/:;=?@~]`;
const ESCAPED = String.raw`%[\dA-Fa-f]{2}`;
const PCHAR = String.raw`(?:[${URIC}--[\/?]]|${ESCAPED})`;
const SEGMENTS = `(?:/${PCHAR}*)*`;
const QUERY = `(?:${URIC}|${ESCAPED})`;
const URI_REFERENCE = new RegExp(
    String.raw`^(?:(?<scheme>[A-Za-z][\d+\-.A-Za-z]*):)?(?://(?:(?:[${URIC}--[\/?@]]|${ESCAPED})*@)?(?:\[(?:(?<ipv6>[\d.:A-Fa-f]+)|[Vv][\dA-Fa-f]+\.[${URIC}--[\/?@]]+)\]|(?:[${URIC}--[\/:?@]]|${ESCAPED})*)(?::\d*)?${SEGMENTS}|/(?:${PCHAR}+${SEGMENTS})?|(?<=:)${PCHAR}+${SEGMENTS}|(?<!:)(?:[${URIC}--[\/:?]]|${ESCAPED})+${SEGMENTS})?(?:\?${QUERY}*)?(?:#${QUERY}*)?$`,
    'v',
);
const TIMESTAMP = /^(?<date>\d{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01]))T(?:[01]\d|2[0-3]):[0-5]\d:(?:[0-5]\d|(?<leap>60))(?:\.\d+)?(?:Z|[+\-](?:[01]\d|2[0-3]):[0-5]\d)$/v;
const encoder = new TextEncoder();
const decoder = new TextDecoder(encoder.encoding, { fatal: true, ignoreBOM: true });

// --- [TYPES] ---------------------------------------------------------------------------

const parseUri = (text: string) => Option.fromNullOr(URI_REFERENCE.exec(text)).pipe(Option.filter(({ groups }) => groups?.['ipv6'] === undefined || Result.isSuccess(NetAddress.ipv6FromString(groups['ipv6']))));
const JsonText = Schema.fromJsonString(Schema.Unknown);
const Text = Schema.String.check(Schema.isPattern(/^[^\p{Cc}\p{Cs}\p{Noncharacter_Code_Point}]*$/v, { expected: 'CloudEvents String without control characters, surrogates, or noncharacters' }));
const NonEmptyText = Text.check(Schema.isNonEmpty());
const Int32 = Schema.Finite.check(Schema.isInt32());
const UriReference = Schema.String.check(
    Schema.isNonEmpty(),
    Schema.makeFilter((value) => Option.isSome(parseUri(value)), { expected: 'RFC 3986 URI-reference' }),
);
const Uri = Schema.String.check(Schema.makeFilter((value) => Option.exists(parseUri(value), ({ groups }) => groups?.['scheme'] !== undefined), { expected: 'RFC 3986 absolute URI' }));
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
                            leap === undefined
                                ? DateTime.make(text)
                                : DateTime.make(text.replace(':60', ':59')).pipe(
                                      Option.filter((instant) => DateTime.formatIso(instant).includes('T23:59:59')),
                                      Option.map(DateTime.add({ seconds: 1 })),
                                  ),
                        ),
                        Effect.fromOption(() => new SchemaIssue.InvalidValue({ expected: 'RFC 3339 timestamp' }, text, options)),
                    ),
                encode: flow(DateTime.formatIso, Effect.succeed),
            }),
        ),
    ),
]);
const AttributeValue = Schema.Union([Schema.Boolean, Int32, Text, Schema.Uint8Array, Schema.DateTimeUtc]);
const attributes = {
    specversion: Schema.tag('1.0'),
    id: NonEmptyText,
    source: UriReference,
    type: NonEmptyText,
    datacontenttype: Schema.optionalKey(Text.check(Schema.makeFilter((value) => Predicate.isNotNull(MIMEType.parse(value)), { expected: 'RFC 2046 media type' }))),
    dataschema: Schema.optionalKey(Uri),
    subject: Schema.optionalKey(NonEmptyText),
    time: Schema.optionalKey(Timestamp),
};
const attributeNames = Struct.keys(attributes);
const AttributeName = Schema.String.check(Schema.isPattern(/^[\da-z]+$/v), Schema.makeFilter(Schema.Literals(['data', ...attributeNames]).pipe(Schema.is, Predicate.not), { expected: 'extension attribute name' }));

type Payload = Data.TaggedEnum<{ Binary: { readonly bytes: Uint8Array }; Json: { readonly value: unknown }; Text: { readonly text: string } }>;
const Payload = Data.taggedEnum<Payload>();

class CloudEvent<T = unknown> extends Schema.Class<CloudEvent, { readonly brand: unique symbol }>('CloudEvent')({
    ...attributes,
    extensions: Schema.Record(Schema.String, AttributeValue)
        .check(Schema.isPropertyNames(AttributeName))
        .pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    data: Schema.Option(Schema.Unknown).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
}) {
    declare readonly data: Option.Option<T>;

    // --- [ATTRIBUTES]

    static readonly AttributeName = AttributeName;
    static readonly RecommendedAttributeName = AttributeName.check(Schema.isPattern(/^[a-z]/v), Schema.isMaxLength(20));
    static readonly AttributeValue = AttributeValue;
    static readonly Boolean = Schema.Union([Schema.Boolean, Schema.Literals(['true', 'false']).pipe(Schema.decodeTo(Schema.Boolean, SchemaTransformation.transform({ decode: (text) => text === 'true', encode: (flag): 'true' | 'false' => `${flag}` })))]);
    static readonly Integer = Schema.Union([Int32, Schema.String.check(Schema.isPattern(/^(?:0|-?[1-9]\d*)$/v, { expected: 'canonical integer' })).pipe(Schema.decodeTo(Int32, SchemaTransformation.numberFromString))]);
    static readonly String = Text;
    static readonly NonEmptyString = NonEmptyText;
    static readonly Binary = Schema.Union([Schema.Uint8Array, Schema.Uint8ArrayFromBase64]);
    static readonly Uri = Uri;
    static readonly UriReference = UriReference;
    static readonly Timestamp = Timestamp;

    attributes(): Record.ReadonlyRecord<string, typeof AttributeValue.Type> {
        return { ...Struct.pick<CloudEvent, typeof attributeNames>(this, attributeNames), ...this.extensions };
    }

    static readonly canonicalValue: (value: typeof AttributeValue.Type) => string | number | boolean = Match.type<typeof AttributeValue.Type>().pipe(Match.when(Predicate.isUint8Array, Base64.encode), Match.when(DateTime.isDateTime, DateTime.formatIso), Match.orElse(Function.identity<string | number | boolean>));

    // --- [CONSTRUCTION]

    static readonly #decode = Schema.decodeUnknownResult(CloudEvent);

    static readonly of = <D>(fields: ConstructorParameters<typeof CloudEvent>[0] & { readonly data?: Option.Option<D> }): Result.Result<CloudEvent<D>, CloudEventError> => Result.try({ try: () => new CloudEvent<D>(fields), catch: CloudEventError.from({ _tag: 'Malformed' }, CloudEvent.identifier) });

    static readonly fromAttributes = (record: Record.ReadonlyRecord<string, unknown>, data: Option.Option<unknown>): Result.Result<CloudEvent, Schema.SchemaError> => {
        const nonNullRecord = Record.filter(record, Predicate.isNotNullish);
        return CloudEvent.#decode({ ...Struct.pick(nonNullRecord, attributeNames), extensions: Struct.omit(nonNullRecord, attributeNames), data });
    };

    static readonly create = Effect.fnUntraced(function* <D>(fields: Omit<ConstructorParameters<typeof CloudEvent>[0], 'id'> & { readonly id?: string | undefined; readonly data?: Option.Option<D> }) {
        const id = fields.id ?? (yield* SecureRandom.SecureRandom.use((random) => random.uuidV7()));
        const time = fields.time ?? (yield* DateTime.now);
        return yield* Effect.fromResult(CloudEvent.of<D>({ ...fields, id, time }));
    });

    with<D = T>(patch: Partial<ConstructorParameters<typeof CloudEvent>[0]> & { readonly data?: Option.Option<D> }): Result.Result<CloudEvent<D>, CloudEventError> {
        return CloudEvent.of<D>({ ...this, ...patch });
    }

    // --- [DATA]

    static readonly decodeText = (content: Uint8Array | string, charset?: string): Result.Result<string, CloudEventError> =>
        Predicate.isString(content) ? Result.succeed(content) : Result.try({ try: () => (charset === undefined ? decoder : new TextDecoder(charset, { fatal: true, ignoreBOM: true })).decode(content), catch: malformedData });

    static readonly decodeData = (content: Uint8Array | string, contentType: string | undefined): Result.Result<unknown, CloudEventError> => {
        const type = parseMediaType(contentType);
        return contentOf(type).decode(content, type?.parameters.get('charset'));
    };

    payload(): Result.Result<Option.Option<Payload>, CloudEventError> {
        return Result.transposeMapOption(this.data, (value: unknown): Result.Result<Payload, CloudEventError> => (Predicate.isUint8Array(value) ? Result.succeed(Payload.Binary({ bytes: value })) : contentOf(parseMediaType(this.datacontenttype)).toPayload(value)));
    }

    body(): Result.Result<Option.Option<{ readonly bytes: Uint8Array; readonly contentType: string }>, CloudEventError> {
        const { datacontenttype = 'application/json' } = this;
        return Result.flatMap(
            this.payload(),
            Result.transposeMapOption(
                Payload.$match({
                    Binary: ({ bytes }) => Result.succeed({ bytes, contentType: this.datacontenttype ?? 'application/octet-stream' }),
                    Json: ({ value }) => Result.mapBoth(encodeJson(value), { onSuccess: (text) => encodeText(text, datacontenttype), onFailure: malformedData }),
                    Text: ({ text }) => Result.succeed(encodeText(text, datacontenttype)),
                }),
            ),
        );
    }

    static readonly recommendedWireSize = ByteSize.kibibytes(64);

    wireSize(): Result.Result<ByteSize.ByteSize, CloudEventError> {
        return Result.map(this.body(), (body) => ByteSize.bytes(Number.sumAll([...Record.collect(this.attributes(), (name, value) => name.length + encoder.encode(`${CloudEvent.canonicalValue(value)}`).byteLength), ...Option.toArray(body).map(({ bytes }) => bytes.byteLength)])));
    }

    // --- [TELEMETRY]

    static readonly TraceState = Context.Reference<Option.Option<string>>('@rasm/cloudevents/event/TraceState', { defaultValue: Option.none });

    spanAttributes(): Record.ReadonlyRecord<string, string> {
        return { [ATTR_CLOUDEVENTS_EVENT_ID]: this.id, [ATTR_CLOUDEVENTS_EVENT_SOURCE]: this.source, [ATTR_CLOUDEVENTS_EVENT_SPEC_VERSION]: this.specversion, [ATTR_CLOUDEVENTS_EVENT_TYPE]: this.type, ...(this.subject !== undefined && { [ATTR_CLOUDEVENTS_EVENT_SUBJECT]: this.subject }) };
    }

    traceContext() {
        const { traceparent, tracestate, baggage } = Record.filterMap(this.extensions, (value) => (Predicate.isString(value) && value.trim() !== '' ? Result.succeed(value.trim()) : Result.failVoid));
        const annotations = Context.make(CloudEvent.TraceState, Option.fromUndefinedOr(tracestate));
        return { parent: Option.map(HttpTraceContext.w3c(Headers.fromInput({ traceparent })), (span) => Tracer.externalSpan({ ...span, annotations })), baggage: baggage === undefined ? HttpTraceContext.CurrentBaggage.defaultValue() : HttpTraceContext.baggageFromHeader(baggage) };
    }

    spanLink(): Option.Option<Tracer.SpanLink> {
        return Option.map(this.traceContext().parent, (span) => ({ span, attributes: this.spanAttributes() }));
    }

    injectTraceContext(): Effect.Effect<CloudEvent<T>> {
        return Effect.gen({ self: this }, function* () {
            const [isTracerEnabled, isPropagationDisabled, current, baggage] = yield* Effect.all([References.TracerEnabled, Tracer.DisablePropagation, Effect.option(Effect.currentParentSpan), HttpTraceContext.CurrentBaggage]);
            const sender = Option.filter(current, () => isTracerEnabled && !isPropagationDisabled);
            const traceparent = Option.flatMap(sender, (span) => Headers.get(HttpTraceContext.toHeaders(span), 'traceparent'));
            const spans = Array.unfold(
                sender,
                Option.map((span) => [span, span._tag === 'Span' ? span.parent : Option.none()]),
            );
            const traceState = Option.flatMap(Array.last(spans), ({ annotations }) => Context.get(annotations, CloudEvent.TraceState));
            const extensions = {
                ...(Option.isSome(traceparent) ? Struct.omit(this.extensions, ['tracestate']) : this.extensions),
                ...Record.getSomes({ traceparent, tracestate: Option.andThen(traceparent, Option.filter(traceState, isNonEmptyText)), baggage: Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), (header) => !isPropagationDisabled && header !== '') }),
            };
            return yield* this.with({ extensions }).pipe(Effect.fromResult, Effect.orDie);
        });
    }

    withSpan<A, E, R>(name: string, effect: Effect.Effect<A, E, R>, { links = [], ...options }: Tracer.SpanOptions = {}) {
        const { parent, baggage } = this.traceContext();
        const isParentChosen = options.parent !== undefined || options.root === true;
        const relatedSpans = [...Array.fromNullishOr(options.parent), ...links.map(Struct.get('span'))];
        const unlinkedParent = Option.filter(parent, ({ traceId, spanId }) => isParentChosen && !relatedSpans.some((span) => span.traceId === traceId && span.spanId === spanId));
        return effect.pipe(
            baggage.size > 0 ? Effect.provideService(HttpTraceContext.CurrentBaggage, baggage) : Function.identity,
            Effect.withSpan(name, { ...(!isParentChosen && Record.getSomes({ parent })), ...options, attributes: { ...this.spanAttributes(), ...options.attributes }, links: [...links, ...Option.toArray(unlinkedParent).map((span) => ({ span, attributes: {} }))] }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const malformedData = CloudEventError.from({ _tag: 'Malformed' }, 'data');
const encodeJson = Schema.encodeUnknownResult(JsonText);
const parseJson = Schema.decodeResult(JsonText);
const isNonEmptyText = Schema.is(NonEmptyText);

const parseMediaType = (contentType: string | undefined) => (contentType === undefined ? undefined : MIMEType.parse(contentType));

const encodeText = (text: string, contentType: string) => ({
    bytes: encoder.encode(text),
    contentType: Option.fromNullishOr(parseMediaType(contentType)).pipe(
        Option.filter(({ parameters }) => Result.try(() => new TextDecoder(parameters.get('charset')).encoding).pipe(Result.getOrElse(Function.constUndefined)) !== encoder.encoding),
        Option.match({
            onNone: () => contentType,
            onSome: (type) => {
                type.parameters.set('charset', encoder.encoding);
                return type.toString();
            },
        }),
    ),
});

const decodeJson = (content: Uint8Array | string) => Result.flatMap(CloudEvent.decodeText(content), (text) => Result.mapError(parseJson(text.trimStart()), malformedData));
const toJsonPayload = (value: unknown) => Result.succeed(Payload.Json({ value }));
const toTextPayload = (value: unknown) => (Predicate.isString(value) ? Result.succeed(Payload.Text({ text: value })) : Result.fail(malformedData()));

const contents = {
    json: { toPayload: toJsonPayload, decode: decodeJson },
    text: { toPayload: toTextPayload, decode: CloudEvent.decodeText },
    binary: { toPayload: toTextPayload, decode: Result.succeed<Uint8Array | string> },
    unspecified: { toPayload: toJsonPayload, decode: (content: Uint8Array | string) => (Predicate.isString(content) ? Result.succeed(content) : Result.orElse(decodeJson(content), () => Result.succeed(content))) },
};

const contentOf = Match.type<ReturnType<typeof parseMediaType>>().pipe(
    Match.when(undefined, () => contents.unspecified),
    Match.when({ subtype: (subtype) => /(?:^|\+)json$/v.test(subtype) }, () => contents.json),
    Match.when(
        (type) => type?.type === 'text' || type?.isXML() === true,
        () => contents.text,
    ),
    Match.orElse(() => contents.binary),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvent };
