import { Array, Data, Function, Iterable, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEADER_WHITESPACE = /^[\t ]+|(?<![\t ])[\t ]+$/gv;
const QUOTED_STRING = /^"(?<quoted>(?:[\t !#-\[\]-~\u{80}-\u{10FFFF}]|\\[\t -~\u{80}-\u{10FFFF}])*)"$/v;
const QUOTED_PAIR = /\\(?<char>.)/gsv;
const PERCENT_UNSAFE = /[^!#$&-~]+/gv;
const STRUCTURED = /^application\/cloudevents(?<batched>-batch)?\+./v;

// --- [MODELS] --------------------------------------------------------------------------

const attributeText = (raw: unknown, name: string) => Result.liftPredicate(raw, Predicate.isString, CloudEventError.from({ _tag: 'Malformed' }, name));
const formats = {
    Percent: {
        encode: (value: string) => value.replaceAll(PERCENT_UNSAFE, encodeURIComponent),
        decode: (raw: unknown, name: string) =>
            attributeText(raw, name).pipe(
                Result.map((text) => text.replaceAll(HEADER_WHITESPACE, '')),
                Result.flatMap((trimmed) => Result.fromOption(trimmed.startsWith('"') ? Option.map(Option.fromUndefinedOr(QUOTED_STRING.exec(trimmed)?.groups?.['quoted']), (quoted) => quoted.replaceAll(QUOTED_PAIR, '$<char>')) : Option.some(trimmed), CloudEventError.from({ _tag: 'Malformed' }, name))),
                Result.flatMap((text) => Result.try({ try: () => decodeURIComponent(text), catch: CloudEventError.from({ _tag: 'Malformed' }, name) })),
            ),
    },
    Plain: { encode: Function.identity<string>, decode: attributeText },
    Native: { encode: Function.identity<string>, decode: Result.succeed<unknown> },
};
const Values = Schema.Literals(Struct.keys(formats));

class ProtocolBinding extends Data.Class<{ readonly prefixes: Array.NonEmptyReadonlyArray<string>; readonly normalize: (key: string) => string; readonly values: typeof Values.Type; readonly prefixedContentType: boolean }> {
    // --- [BINDINGS]

    static readonly Values = Values;

    static readonly http = new ProtocolBinding({ prefixes: ['ce-'], normalize: String.toLowerCase, values: 'Percent', prefixedContentType: false });
    static readonly kafka = new ProtocolBinding({ prefixes: ['ce_'], normalize: Function.identity, values: 'Plain', prefixedContentType: false });
    static readonly nats = new ProtocolBinding({ prefixes: ['ce-'], normalize: String.toLowerCase, values: 'Plain', prefixedContentType: true });
    static readonly mqtt5 = new ProtocolBinding({ prefixes: [''], normalize: Function.identity, values: 'Plain', prefixedContentType: false });
    static readonly amqp = new ProtocolBinding({ prefixes: ['cloudEvents_', 'cloudEvents:'], normalize: Function.identity, values: 'Native', prefixedContentType: false });

    static readonly Mode = Schema.Literals(['Binary', 'Structured', 'Batched', 'Unknown']);

    // --- [HEADERS]

    readonly #prefixes = this.prefixes.map((prefix) => this.normalize(prefix));

    #contentType(headers: Record.ReadonlyRecord<string, unknown>) {
        return Record.findFirst(headers, (value, key) => value !== undefined && this.normalize(key) === 'content-type').pipe(
            Option.map(([, value]) => value),
            Option.filter(Predicate.isString),
            Option.map(String.trim),
            Option.filter(String.isNonEmpty),
        );
    }

    #attributes(headers: Record.ReadonlyRecord<string, unknown>) {
        return Iterable.filterMap(Record.keys(headers), (key) => {
            const value = headers[key];
            const name = this.normalize(key);
            const prefix = this.#prefixes.find((candidate) => name.startsWith(candidate));
            return value === undefined || name === 'content-type' || prefix === undefined ? Result.failVoid : Result.succeed([name.slice(prefix.length), value] as const);
        });
    }

    mode(headers: Record.ReadonlyRecord<string, unknown>): typeof ProtocolBinding.Mode.Type {
        return this.#contentType(headers).pipe(
            Option.flatMapNullishOr((type) => MIMEType.parse(type)?.essence),
            Option.flatMapNullishOr((essence) => STRUCTURED.exec(essence)?.groups),
            Option.match({ onSome: ({ batched }) => (batched === undefined ? 'Structured' : 'Batched'), onNone: () => (Iterable.some(this.#attributes(headers), ([name]) => name === 'specversion') ? 'Binary' : 'Unknown') }),
        );
    }

    // --- [VALUES]

    #encodeValues(attributes: CloudEvent['extensions']): Result.Result<Record.ReadonlyRecord<string, string>, CloudEventError> {
        return CloudEvent.encodeAttributes(attributes).pipe(
            Result.map((values) => Record.map(values, (value) => formats[this.values].encode(`${value}`))),
            Result.mapError(CloudEventError.from({ _tag: 'Malformed' }, 'attributes')),
        );
    }

    // --- [MESSAGES]

    encode(event: CloudEvent): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly body: Option.Option<Uint8Array> }, CloudEventError> {
        return this.#message(event, (attributes) => this.#encodeValues(attributes));
    }

    encodeNative(event: CloudEvent): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, CloudEvent['extensions'][string]>; readonly body: Option.Option<Uint8Array> }, CloudEventError> {
        return this.#message<CloudEvent['extensions'][string]>(event, (attributes) => (this.values === 'Native' ? Result.succeed(attributes) : this.#encodeValues(attributes)));
    }

    decode(headers: Record.ReadonlyRecord<string, unknown>, body?: Uint8Array): Result.Result<CloudEvent, CloudEventError> {
        return Result.gen(this, function* () {
            const raw = yield* Result.liftPredicate(Record.fromEntries(this.#attributes(headers)), (attributes) => this.prefixedContentType || !Record.has(attributes, 'datacontenttype'), CloudEventError.from({ _tag: 'Malformed' }, `${Array.headNonEmpty(this.prefixes)}datacontenttype`));
            const attributes = yield* Result.all(Record.map<string, unknown, Result.Result<unknown, CloudEventError>>(raw, formats[this.values].decode));
            const datacontenttype = Record.get(attributes, 'datacontenttype').pipe(
                Option.filter(Predicate.isString),
                Option.orElse(() => this.#contentType(headers)),
                Option.getOrUndefined,
            );
            const data = yield* Option.fromUndefinedOr(body).pipe(
                Option.filter((bytes) => bytes.byteLength > 0),
                Result.transposeMapOption((bytes) => CloudEvent.decodeData(bytes, CloudEvent.MediaType.of(datacontenttype))),
            );
            return yield* Result.mapError(CloudEvent.fromAttributes({ ...attributes, datacontenttype }, data), CloudEventError.from({ _tag: 'Malformed' }, CloudEvent.identifier));
        });
    }

    #message<V>(event: CloudEvent, encodeValues: (attributes: CloudEvent['extensions']) => Result.Result<Record.ReadonlyRecord<string, V>, CloudEventError>) {
        return Result.flatMap(event.body, (body) => {
            const contentType = body.pipe(
                Option.flatMapNullishOr(Struct.get('contentType')),
                Option.orElse(() => Option.fromUndefinedOr(event.datacontenttype)),
            );
            const values = encodeValues({ ...Struct.omit(event.attributes, ['datacontenttype']), ...Record.getSomes({ datacontenttype: this.prefixedContentType ? contentType : Option.none() }) });
            return Result.map(values, (encoded) => ({ headers: { ...Record.mapKeys(encoded, (name) => `${Array.headNonEmpty(this.prefixes)}${name}`), ...Record.getSomes({ 'content-type': this.prefixedContentType ? Option.none() : contentType }) }, body: Option.map(body, Struct.get('bytes')) }));
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtocolBinding };
