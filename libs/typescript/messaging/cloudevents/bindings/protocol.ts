import { Array, Data, DateTime, Function, Iterable, Option, Predicate, Record, Result, String, Struct } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';
import type { EventFormat } from '#/format';
import { JsonFormat } from '#/formats/json';

// --- [VALUES] --------------------------------------------------------------------------

const HEADER_WHITESPACE = /^[\t ]+|(?<![\t ])[\t ]+$/gv;
const QUOTED_STRING = /^"(?<quoted>(?:[\t !#-\[\]-~\u{80}-\u{10FFFF}]|\\[\t -~\u{80}-\u{10FFFF}])*)"$/v;
const QUOTED_PAIR = /\\(?<char>.)/gsv;
const PERCENT_UNSAFE = /[^!#$&-~]+/gv;
const STRUCTURED = /^application\/cloudevents(?<batched>-batch)?(?:\+|$)/v;
const encoder = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

type Attribute = typeof CloudEvent.AttributeValue.Type;
interface ValueEncoding<Value> {
    readonly encode: (value: Attribute) => Value;
    readonly decode: (raw: unknown, name: string) => Result.Result<unknown, CloudEventError>;
}

class ProtocolBinding<out Value = unknown, in Content extends CloudEvent | readonly CloudEvent[] = CloudEvent> extends Data.Class<{
    readonly prefixes: Array.NonEmptyReadonlyArray<string>;
    readonly normalize: (header: string) => string;
    readonly prefixedContentType: boolean;
    readonly valueEncoding: ValueEncoding<Value>;
    readonly formats: Array.NonEmptyReadonlyArray<EventFormat>;
}> {
    // --- [VALUE_ENCODINGS]

    static readonly text = {
        encode: (value) => `${CloudEvent.canonicalValue(value)}`,
        decode: (raw, name) => Result.liftPredicate(raw, Predicate.or(Predicate.isString, Predicate.isUint8Array), CloudEventError.from({ _tag: 'Malformed' }, name)).pipe(Result.flatMap(CloudEvent.decodeText)),
    } as const satisfies ValueEncoding<string>;

    static readonly percentEncoded = {
        encode: (value) => ProtocolBinding.text.encode(value).replaceAll(PERCENT_UNSAFE, encodeURIComponent),
        decode: (raw, name) => {
            const malformed = CloudEventError.from({ _tag: 'Malformed' }, name);
            return ProtocolBinding.text.decode(raw, name).pipe(
                Result.map((text) => text.replaceAll(HEADER_WHITESPACE, '')),
                Result.flatMap((text) => (text.startsWith('"') ? Result.fromNullishOr(QUOTED_STRING.exec(text)?.groups?.['quoted']?.replaceAll(QUOTED_PAIR, '$<char>'), malformed) : Result.succeed(text))),
                Result.flatMap((text) => Result.try({ try: () => decodeURIComponent(text), catch: malformed })),
            );
        },
    } as const satisfies ValueEncoding<string>;

    static readonly native = { encode: (value) => (DateTime.isDateTime(value) ? DateTime.toDateUtc(value) : value), decode: (raw, name) => (raw instanceof Date ? Result.fromOption(DateTime.make(raw), CloudEventError.from({ _tag: 'Malformed' }, name)) : Result.succeed(raw)) } as const satisfies ValueEncoding<
        Exclude<Attribute, DateTime.Utc> | Date
    >;

    // --- [PROTOCOLS]

    static readonly http = new ProtocolBinding<string, CloudEvent | readonly CloudEvent[]>({ prefixes: ['ce-'], normalize: String.toLowerCase, prefixedContentType: false, valueEncoding: ProtocolBinding.percentEncoded, formats: [JsonFormat] });
    static readonly nats = new ProtocolBinding<string>({ ...ProtocolBinding.http, prefixedContentType: true });
    static readonly kafka = new ProtocolBinding<string>({ ...ProtocolBinding.http, prefixes: ['ce_'], normalize: Function.identity, valueEncoding: ProtocolBinding.text });
    static readonly mqtt5 = new ProtocolBinding<string>({ ...ProtocolBinding.kafka, prefixes: [''] });
    static readonly amqp = new ProtocolBinding({ ...ProtocolBinding.kafka, prefixes: ['cloudEvents_', 'cloudEvents:'], valueEncoding: ProtocolBinding.native });

    // --- [MESSAGES]

    readonly #decoders = Record.fromEntries(
        this.formats.flatMap((format) => [[format.mediaType, (body: string | Uint8Array) => Result.map(format.decode(body), Array.of<CloudEvent>)] as const, ...(format.batch === undefined ? [] : [[format.batchMediaType, (body: string | Uint8Array) => format.decodeBatch(body)] as const])]),
    );

    contentMode(headers: Record.ReadonlyRecord<string, unknown>): 'Binary' | 'Structured' | 'Batched' | 'Unknown' {
        return Option.match(Option.fromNullOr(STRUCTURED.exec(essenceOf(contentTypeOf(headers)))), { onNone: () => (Iterable.some(this.#attributes(headers), ([name]) => name === 'specversion') ? 'Binary' : 'Unknown'), onSome: ({ groups }) => (groups?.['batched'] === undefined ? 'Structured' : 'Batched') });
    }

    encode(content: Content, format?: EventFormat): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, Value | string>; readonly body: Option.Option<Uint8Array> }, CloudEventError> {
        const carried: CloudEvent | readonly CloudEvent[] = content;
        return format === undefined && !Predicate.isIterable(carried)
            ? Result.map(carried.body(), (body) => {
                  const contentType = Option.match(body, { onNone: () => carried.datacontenttype, onSome: Struct.get('contentType') });
                  const declared = contentType === undefined ? {} : { [this.prefixedContentType ? `${this.prefixes[0]}datacontenttype` : 'content-type']: contentType };
                  const attributes = Record.mapEntries(Struct.omit(carried.attributes(), ['datacontenttype']), (value, name) => [`${this.prefixes[0]}${name}`, this.valueEncoding.encode(value)]);
                  return { headers: { ...attributes, ...declared }, body: Option.map(body, Struct.get('bytes')) };
              })
            : Result.map((format ?? this.formats[0]).encode(carried), ({ contentType, body }) => ({ headers: { 'content-type': contentType }, body: Option.some(Predicate.isString(body) ? encoder.encode(body) : body) }));
    }

    decode(headers: Record.ReadonlyRecord<string, unknown>, body?: string | Uint8Array | null): Result.Result<readonly CloudEvent[], CloudEventError> {
        const contentType = contentTypeOf(headers);
        return this.contentMode(headers) === 'Binary'
            ? Result.map(this.#decodeBinary(headers, contentType, body), Array.of)
            : Record.get(this.#decoders, essenceOf(contentType)).pipe(
                  Result.fromOption(() => CloudEventError.of({ _tag: 'UnsupportedMediaType', received: Option.fromUndefinedOr(contentType), expected: Record.keys(this.#decoders) }, 'content-type')),
                  Result.flatMap((decode) => decode(body ?? '')),
              );
    }

    #attributes(headers: Record.ReadonlyRecord<string, unknown>) {
        return Iterable.filterMap(Record.toEntries(headers), ([header, value]) => {
            const name = this.normalize(header);
            const prefix = this.prefixes.find((candidate) => name.startsWith(candidate));
            return value === undefined || prefix === undefined || name.toLowerCase() === 'content-type' ? Result.failVoid : Result.succeed([name.slice(prefix.length), value] as const);
        });
    }

    #decodeBinary(headers: Record.ReadonlyRecord<string, unknown>, contentType: string | undefined, body: string | Uint8Array | null | undefined) {
        return Result.gen(this, function* () {
            const attributes = yield* Result.all(Record.map(Record.fromEntries(this.#attributes(headers)), (raw, name): Result.Result<unknown, CloudEventError> => this.valueEncoding.decode(raw, name)));
            const { datacontenttype = contentType } = attributes;
            yield* contentType === undefined || contentType === datacontenttype ? Result.succeed(contentType) : Result.fail(CloudEventError.of({ _tag: 'Malformed' }, `${this.prefixes[0]}datacontenttype`));
            const content = Option.fromNullishOr(body).pipe(Option.filter(({ length }) => length > 0));
            const data = yield* Result.transposeMapOption(content, (held) => CloudEvent.decodeData(held, Predicate.isString(datacontenttype) ? datacontenttype : undefined));
            return yield* Result.mapError(CloudEvent.fromAttributes({ ...attributes, datacontenttype }, data), CloudEventError.from({ _tag: 'Malformed' }, CloudEvent.identifier));
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const essenceOf = (contentType = '') => MIMEType.parse(contentType)?.essence ?? '';

const contentTypeOf = (headers: Record.ReadonlyRecord<string, unknown>) =>
    Record.findFirst(headers, (value, name) => value !== undefined && name.toLowerCase() === 'content-type').pipe(
        Option.flatMap(([name, value]) => Result.getSuccess(ProtocolBinding.text.decode(value, name))),
        Option.map(String.trim),
        Option.filter(String.isNonEmpty),
        Option.getOrUndefined,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtocolBinding };
