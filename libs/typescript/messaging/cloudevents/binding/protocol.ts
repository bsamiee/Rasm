import { Array, Data, Function, Match, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { MIMEType } from 'whatwg-mimetype';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HEADER_VALUE = /^[ \t]*(?:"(?<quoted>(?:[\t !#-[\]-~\u{80}-\u{10FFFF}]|\\[\t -~\u{80}-\u{10FFFF}])*)"|(?!")(?<plain>.*?))[ \t]*$/su;
const QUOTED_PAIR = /\\(?<char>.)/gsu;
const PERCENT_UNSAFE = /[^!#$&-~]+/gu;
const STRUCTURED = /^application\/cloudevents(?<batched>-batch)?\+./u;

// --- [MODELS] --------------------------------------------------------------------------

const Values = Schema.TaggedUnion({ Percent: {}, Plain: {}, Native: {} });

class ProtocolBinding extends Data.Class<{
    readonly prefixes: Array.NonEmptyReadonlyArray<string>;
    readonly normalize: (key: string) => string;
    readonly values: typeof Values.Type;
    readonly prefixedContentType: boolean;
}> {
    // --- [BINDINGS]

    static readonly Values = Values;

    static readonly http = new ProtocolBinding({ prefixes: ['ce-'], normalize: String.toLowerCase, values: Values.cases.Percent.make({}), prefixedContentType: false });
    static readonly kafka = new ProtocolBinding({ prefixes: ['ce_'], normalize: Function.identity, values: Values.cases.Plain.make({}), prefixedContentType: false });
    static readonly nats = new ProtocolBinding({ prefixes: ['ce-'], normalize: String.toLowerCase, values: Values.cases.Plain.make({}), prefixedContentType: true });
    static readonly mqtt5 = new ProtocolBinding({ prefixes: [''], normalize: Function.identity, values: Values.cases.Plain.make({}), prefixedContentType: false });
    static readonly amqp = new ProtocolBinding({ prefixes: ['cloudEvents_', 'cloudEvents:'], normalize: Function.identity, values: Values.cases.Native.make({}), prefixedContentType: false });

    static readonly Mode = Schema.TaggedUnion({ Binary: {}, Structured: {}, Batched: {}, Unknown: {} });

    // --- [HEADERS]

    #header(headers: Record.ReadonlyRecord<string, unknown>, name: string): Option.Option<string> {
        return Record.findFirst(headers, (value, key) => value !== undefined && this.normalize(key) === name).pipe(
            Option.map(([, value]) => value),
            Option.filter(Predicate.isString),
            Option.map(String.trim),
            Option.filter(String.isNonEmpty),
        );
    }

    #attributes(headers: Record.ReadonlyRecord<string, unknown>): Record.ReadonlyRecord<string, unknown> {
        return Record.fromEntries(
            Record.toEntries(headers).flatMap(([key, raw]) =>
                Option.toArray(
                    Array.findFirst(this.prefixes, (prefix) => this.normalize(key).startsWith(this.normalize(prefix))).pipe(
                        Option.filter(() => raw !== undefined && this.normalize(key) !== 'content-type'),
                        Option.map((prefix) => [this.normalize(key).slice(prefix.length), raw] as const),
                    ),
                ),
            ),
        );
    }

    mode(headers: Record.ReadonlyRecord<string, unknown>) {
        const structured = this.#header(headers, 'content-type').pipe(
            Option.flatMapNullishOr((type) => MIMEType.parse(type)?.essence),
            Option.flatMapNullishOr((essence) => STRUCTURED.exec(essence)?.groups),
            Option.getOrUndefined,
        );
        return Match.value({ structured, binary: Record.has(this.#attributes(headers), 'specversion') }).pipe(
            Match.when({ structured: { batched: Match.defined } }, () => ProtocolBinding.Mode.cases.Batched.make({})),
            Match.when({ structured: Match.defined }, () => ProtocolBinding.Mode.cases.Structured.make({})),
            Match.when({ binary: true }, () => ProtocolBinding.Mode.cases.Binary.make({})),
            Match.orElse(() => ProtocolBinding.Mode.cases.Unknown.make({})),
        );
    }

    // --- [VALUES]

    #encodeValues(attributes: CloudEvent['extensions']): Result.Result<Record.ReadonlyRecord<string, string>, CloudEventError> {
        return CloudEvent.encodeAttributes(attributes).pipe(
            Result.map((values) => Record.map(values, (value) => (Values.guards.Percent(this.values) ? `${value}`.replaceAll(PERCENT_UNSAFE, encodeURIComponent) : `${value}`))),
            Result.mapError(CloudEventError.of({ _tag: 'Malformed' }, 'attributes')),
        );
    }

    #decodeValue(name: string, value: unknown): Result.Result<unknown, CloudEventError> {
        return Match.value({ raw: value, values: this.values }).pipe(
            Match.when({ raw: Predicate.isString, values: Values.guards.Percent }, ({ raw }) =>
                Option.fromUndefinedOr(HEADER_VALUE.exec(raw)?.groups).pipe(
                    Option.map(({ quoted, plain = '' }) => quoted?.replaceAll(QUOTED_PAIR, '$<char>') ?? plain),
                    Result.fromOption(CloudEventError.of({ _tag: 'Malformed' }, name)),
                    Result.flatMap((text) => Result.try({ try: () => decodeURIComponent(text), catch: CloudEventError.of({ _tag: 'Malformed' }, name) })),
                ),
            ),
            Match.when({ raw: Predicate.isString }, ({ raw }) => Result.succeed(raw)),
            Match.when({ values: Values.guards.Native }, ({ raw }) => Result.succeed(raw)),
            Match.orElse(() => Result.fail(CloudEventError.of({ _tag: 'Malformed' }, name)())),
        );
    }

    // --- [MESSAGES]

    encode(event: CloudEvent): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly body: Option.Option<Uint8Array> }, CloudEventError> {
        return this.#message(event, (attributes) => this.#encodeValues(attributes));
    }

    encodeNative(event: CloudEvent): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, CloudEvent['extensions'][string]>; readonly body: Option.Option<Uint8Array> }, CloudEventError> {
        return this.#message<CloudEvent['extensions'][string]>(event, (attributes) => (Values.guards.Native(this.values) ? Result.succeed(attributes) : this.#encodeValues(attributes)));
    }

    decode(headers: Record.ReadonlyRecord<string, unknown>, body?: Uint8Array): Result.Result<CloudEvent, CloudEventError> {
        return Result.succeed(this.#attributes(headers)).pipe(
            Result.filterOrFail(
                (attributes) => this.prefixedContentType || !Record.has(attributes, 'datacontenttype'),
                () => CloudEventError.of({ _tag: 'Malformed' }, `${Array.headNonEmpty(this.prefixes)}datacontenttype`)(),
            ),
            Result.flatMap((attributes) => Result.all(Record.map(attributes, (value, name) => this.#decodeValue(name, value)))),
            Result.flatMap((attributes) => {
                const datacontenttype = Record.get(attributes, 'datacontenttype').pipe(
                    Option.filter(Predicate.isString),
                    Option.orElse(() => this.#header(headers, 'content-type')),
                    Option.getOrUndefined,
                );
                return Option.fromUndefinedOr(body).pipe(
                    Option.filter((bytes) => bytes.byteLength > 0),
                    Result.transposeMapOption((bytes) => CloudEvent.decodeData(bytes, CloudEvent.MediaType.of(datacontenttype))),
                    Result.flatMap((data) => Result.mapError(CloudEvent.fromAttributes({ ...attributes, datacontenttype }, data), CloudEventError.of({ _tag: 'Malformed' }, CloudEvent.identifier))),
                );
            }),
        );
    }

    #message<V>(event: CloudEvent, encodeValues: (attributes: CloudEvent['extensions']) => Result.Result<Record.ReadonlyRecord<string, V>, CloudEventError>) {
        return Result.flatMap(event.body, (body) => {
            const contentType = body.pipe(
                Option.flatMapNullishOr(Struct.get('contentType')),
                Option.orElse(() => Option.fromUndefinedOr(event.datacontenttype)),
            );
            const values = encodeValues({ ...Struct.omit(event.attributes, ['datacontenttype']), ...Record.getSomes({ datacontenttype: Option.filter(contentType, () => this.prefixedContentType) }) });
            return Result.map(values, (encoded) => ({
                headers: { ...Record.mapKeys(encoded, (name) => `${Array.headNonEmpty(this.prefixes)}${name}`), ...Record.getSomes({ 'content-type': Option.filter(contentType, () => !this.prefixedContentType) }) },
                body: Option.map(body, Struct.get('bytes')),
            }));
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtocolBinding };
