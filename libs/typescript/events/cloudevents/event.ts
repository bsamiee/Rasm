import { Boolean, DateTime, Effect, Match, Number, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, String, pipe } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CloudEventError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface CloudEventInput<T = unknown> extends Pick<CloudEvent, 'id' | 'source' | 'type'>, Partial<Pick<CloudEvent, 'datacontenttype' | 'dataschema' | 'subject' | 'time'>> {
    readonly specversion?: string | undefined;
    readonly extensions?: CloudEvent['extensions'] | undefined;
    readonly data?: T | undefined;
}

interface CloudEventCreateInput<T = unknown> extends Omit<CloudEventInput<T>, 'id' | 'specversion'> {
    readonly id?: string | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TYPE_ID: unique symbol = Symbol.for('@rasm/cloudevents/CloudEvent');
const SPEC_VERSION = '1.0' as const;
const MAX_RECOMMENDED_WIRE_SIZE = 65_536;
const STANDARD_ATTRIBUTES: ReadonlySet<string> = new Set(['specversion', 'id', 'source', 'type', 'datacontenttype', 'dataschema', 'subject', 'time']);
const DISALLOWED_CE_STRING = /[\p{Cc}\p{Noncharacter_Code_Point}]/u;
const RFC3339_STRICT_PATTERN = /^(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})T(?<hour>\d{2}):(?<minute>\d{2}):(?<second>\d{2})(?:\.(?<fraction>\d+))?(?<offset>Z|(?<sign>[+-])(?<offHour>\d{2}):(?<offMin>\d{2}))$/u;
const MEDIA_TYPE_PATTERN = /^[!#$%&'*+\-.^_`|~0-9a-z]+\/[!#$%&'*+\-.^_`|~0-9a-z]+$/u;
const JSON_MEDIA_TYPE_PATTERN = /^(?:(?:application|text)\/json|[!#$%&'*+\-.^_`|~0-9a-z]+\/[!#$%&'*+\-.^_`|~0-9a-z]+\+json)$/u;
const utf8Encoder = new TextEncoder();

const PCHAR = "(?:[A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})";
const PCHAR_NO_COLON = "(?:[A-Za-z0-9._~!$&'()*+,;=@-]|%[0-9A-Fa-f]{2})";
const USERINFO = "(?:[A-Za-z0-9._~!$&'()*+,;=:-]|%[0-9A-Fa-f]{2})*";
const IP_LITERAL = globalThis.String.raw`\[(?:[0-9A-Fa-f:.]+|[vV][0-9A-Fa-f]+\.[A-Za-z0-9._~!$&'()*+,;=:-]+)\]`;
const REG_NAME = "(?:[A-Za-z0-9._~!$&'()*+,;=-]|%[0-9A-Fa-f]{2})*";
const AUTHORITY = `(?:${USERINFO}@)?(?:${IP_LITERAL}|${REG_NAME})(?::\\d*)?`;
const PATH_ABEMPTY = `(?:/${PCHAR}*)*`;
const PATH_ABSOLUTE = `/(?:${PCHAR}+${PATH_ABEMPTY})?`;
const HIER_PART = `(?://${AUTHORITY}${PATH_ABEMPTY}|${PATH_ABSOLUTE}|${PCHAR}+${PATH_ABEMPTY}|)`;
const RELATIVE_PART = `(?://${AUTHORITY}${PATH_ABEMPTY}|${PATH_ABSOLUTE}|${PCHAR_NO_COLON}+${PATH_ABEMPTY}|)`;
const QUERY_OR_FRAGMENT = "(?:[A-Za-z0-9._~!$&'()*+,;=:@/?-]|%[0-9A-Fa-f]{2})*";
const URI_SUFFIX = `(?:\\?${QUERY_OR_FRAGMENT})?(?:#${QUERY_OR_FRAGMENT})?`;
const URI_SCHEME = '[A-Za-z][A-Za-z0-9+.-]*';
const URI_PATTERN = new RegExp(`^${URI_SCHEME}:${HIER_PART}${URI_SUFFIX}$`, 'u');
const URI_REFERENCE_PATTERN = new RegExp(`^(?:${URI_SCHEME}:${HIER_PART}|${RELATIVE_PART})${URI_SUFFIX}$`, 'u');

// --- [MODELS] --------------------------------------------------------------------------

class CloudEvent<T = unknown> {
    // --- [CONSTANTS]

    static readonly SPEC_VERSION = SPEC_VERSION;
    static readonly MAX_RECOMMENDED_WIRE_SIZE = MAX_RECOMMENDED_WIRE_SIZE;
    static readonly STANDARD_ATTRIBUTES = STANDARD_ATTRIBUTES;

    // --- [SCHEMAS]

    static readonly CeString = Schema.String.check(
        Schema.makeFilter((value) => value.isWellFormed() && !DISALLOWED_CE_STRING.test(value), {
            title: 'CeString',
            expected: 'a valid CloudEvents Unicode string without C0/C1 controls, noncharacters, or lone surrogates',
        }),
    );
    static readonly CeNonEmptyString = CloudEvent.CeString.check(Schema.isNonEmpty());
    static readonly CeBoolean = Schema.Boolean;
    static readonly CeInt32 = Schema.Finite.check(Schema.isInt32());
    static readonly CeBinary = Schema.Uint8Array;
    static readonly CeBinaryFromBase64 = Schema.Uint8ArrayFromBase64;
    static readonly CeUri = Schema.String.check(Schema.isPattern(URI_PATTERN, { title: 'CeUri', expected: 'a valid RFC 3986 absolute URI' }));
    static readonly CeUriReference = Schema.String.check(Schema.isNonEmpty(), Schema.isPattern(URI_REFERENCE_PATTERN, { title: 'CeUriReference', expected: 'a non-empty RFC 3986 URI-reference' }));
    static readonly CeTimestampString = Schema.String.check(
        Schema.makeFilter((value) => Option.isSome(CloudEvent.parseTimestamp(value)), {
            title: 'CeTimestampString',
            expected: 'a strict RFC 3339 timestamp with uppercase T and Z or numeric offset',
        }),
    );
    static readonly CeTimestamp = Schema.String.annotate({
        title: 'CeTimestamp',
        expected: 'a strict RFC 3339 timestamp with uppercase T and Z or numeric offset',
    }).pipe(
        Schema.decodeTo(Schema.DateTimeUtc, {
            decode: SchemaGetter.transformEffect((input, options) => Effect.fromOption(CloudEvent.parseTimestamp(input)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ expected: 'a strict RFC 3339 timestamp with uppercase T and Z or numeric offset' }, input, options)))),
            encode: SchemaGetter.transform(DateTime.formatIso),
        }),
    );
    static readonly CeAttributeName = Schema.String.check(
        Schema.isPattern(/^[a-z0-9]+$/u),
        Schema.makeFilter((value) => value !== 'data', {
            title: 'CeAttributeName',
            expected: 'a lowercase ASCII alphanumeric CloudEvents attribute name excluding data',
        }),
    );
    static readonly CeProducerAttributeName = Schema.String.check(
        Schema.isPattern(/^[a-z][a-z0-9]{0,19}$/u),
        Schema.makeFilter((value) => value !== 'data', {
            title: 'CeProducerAttributeName',
            expected: 'a producer CloudEvents attribute name matching ^[a-z][a-z0-9]{0,19}$ excluding data',
        }),
    );
    static readonly CeAttributeValue = Schema.Union([CloudEvent.CeBoolean, CloudEvent.CeInt32, CloudEvent.CeString, CloudEvent.CeBinary, Schema.DateTimeUtc]);

    // --- [PREDICATES]

    static readonly is = (value: unknown): value is CloudEvent => Predicate.hasProperty(value, TYPE_ID);
    static readonly isValidCeString = Schema.is(CloudEvent.CeString);
    static readonly isValidUri = Schema.is(CloudEvent.CeUri);
    static readonly isValidUriReference = Schema.is(CloudEvent.CeUriReference);
    static readonly isValidAttributeName = Schema.is(CloudEvent.CeAttributeName);
    static readonly isStrictProducerAttributeName = Schema.is(CloudEvent.CeProducerAttributeName);
    static readonly isValidAttributeValue = Schema.is(CloudEvent.CeAttributeValue);

    // --- [PARSING]

    static readonly mediaTypeEssence = (contentType: string): string => {
        const semi = contentType.indexOf(';');
        return String.toLowerCase(String.trim(semi === -1 ? contentType : contentType.slice(0, semi)));
    };

    static readonly isJsonMediaType = (contentType: string): boolean => JSON_MEDIA_TYPE_PATTERN.test(CloudEvent.mediaTypeEssence(contentType));

    static readonly parseTimestamp = (value: string): Option.Option<DateTime.Utc> =>
        Option.gen(function* () {
            const groups = yield* Option.fromUndefinedOr(RFC3339_STRICT_PATTERN.exec(value)?.groups);
            const year = globalThis.Number.parseInt(groups['year'] ?? '', 10);
            const month = globalThis.Number.parseInt(groups['month'] ?? '', 10);
            const day = globalThis.Number.parseInt(groups['day'] ?? '', 10);
            const hour = globalThis.Number.parseInt(groups['hour'] ?? '', 10);
            const minute = globalThis.Number.parseInt(groups['minute'] ?? '', 10);
            const second = globalThis.Number.parseInt(groups['second'] ?? '', 10);
            const offHour = groups['offHour'] === undefined ? 0 : globalThis.Number.parseInt(groups['offHour'], 10);
            const offMin = groups['offMin'] === undefined ? 0 : globalThis.Number.parseInt(groups['offMin'], 10);
            yield* Option.liftPredicate(hour <= 23 && minute <= 59 && second <= 60 && offHour <= 23 && offMin <= 59, Boolean.Boolean);
            const millisecond = groups['fraction'] === undefined ? 0 : globalThis.Number.parseInt(groups['fraction'].slice(0, 3).padEnd(3, '0'), 10);
            const base = yield* DateTime.make({ year, month, day, hour, minute, second: second === 60 ? 59 : second, millisecond }).pipe(
                Option.filter((candidate) => {
                    const parts = DateTime.toPartsUtc(candidate);
                    return parts.year === year && parts.month === month && parts.day === day;
                }),
            );
            const delta = { hours: offHour, minutes: offMin };
            const shifted = groups['sign'] === '+' ? DateTime.subtract(base, delta) : DateTime.add(base, delta);
            return yield* second === 60
                ? Option.liftPredicate(shifted, (candidate) => {
                      const utc = DateTime.toPartsUtc(candidate);
                      return utc.hour === 23 && utc.minute === 59;
                  }).pipe(Option.map((candidate) => DateTime.add(candidate, { seconds: 1 })))
                : Option.some(shifted);
        });

    static readonly formatTimestamp = DateTime.formatIso;

    static readonly parseStringAttribute = (attributes: Record.ReadonlyRecord<string, unknown>, name: string): Result.Result<string | undefined, CloudEventError> =>
        Match.value(Record.has(attributes, name) ? attributes[name] : undefined).pipe(
            Match.when(Predicate.isNullish, () => Result.succeed(undefined)),
            Match.when(Predicate.isString, (text) => Result.succeed(text)),
            Match.orElse(() => Result.fail(CloudEventError.invalidAttribute(name, `attribute ${name} must be a string`)())),
        );

    static readonly parseAttributes = (attributes: Record.ReadonlyRecord<string, unknown>) =>
        Result.gen(function* () {
            const required = (name: string) => Result.flatMap(CloudEvent.parseStringAttribute(attributes, name), (raw) => Result.fromNullishOr(raw, CloudEventError.invalidEnvelope(name, `missing required attribute ${name}`)));
            const specversion = yield* required('specversion');
            yield* specversion === SPEC_VERSION ? Result.void : Result.fail(CloudEventError.unsupportedSpecVersion(specversion, SPEC_VERSION)());
            const { time, ...read } = yield* Result.all({
                id: required('id'),
                source: required('source'),
                type: required('type'),
                datacontenttype: CloudEvent.parseStringAttribute(attributes, 'datacontenttype'),
                dataschema: CloudEvent.parseStringAttribute(attributes, 'dataschema'),
                subject: CloudEvent.parseStringAttribute(attributes, 'subject'),
                time: CloudEvent.parseStringAttribute(attributes, 'time'),
            });
            return { ...read, specversion, time: time === undefined ? undefined : yield* Result.fromOption(CloudEvent.parseTimestamp(time), CloudEventError.invalidAttribute('time', 'must be a strict RFC 3339 timestamp')) };
        });

    // --- [SIZING]

    static readonly estimateWireSize = (event: CloudEvent): number =>
        Number.sumAll([
            ...Record.collect(
                {
                    specversion: event.specversion,
                    id: event.id,
                    source: event.source,
                    type: event.type,
                    datacontenttype: event.datacontenttype,
                    dataschema: event.dataschema,
                    subject: event.subject,
                    time: event.time === undefined ? undefined : DateTime.formatIso(event.time),
                },
                (key, value) => (value === undefined ? 0 : key.length + utf8Encoder.encode(value).byteLength),
            ),
            ...Record.collect(
                event.extensions,
                (key, value) =>
                    key.length +
                    Match.value(value).pipe(
                        Match.when(Predicate.isBoolean, (flag) => (flag ? 4 : 5)),
                        Match.when(Predicate.isNumber, (num) => `${num}`.length),
                        Match.when(Predicate.isString, (text) => utf8Encoder.encode(text).byteLength),
                        Match.when(Predicate.isUint8Array, (bytes) => bytes.byteLength),
                        Match.orElse((instant) => DateTime.formatIso(instant).length),
                    ),
            ),
            pipe(
                event.dataOption,
                Option.flatMap(
                    Match.type<unknown>().pipe(
                        Match.when(Predicate.isUint8Array, (bytes) => Option.some(bytes.byteLength)),
                        Match.when(Predicate.isString, (text) => Option.some(utf8Encoder.encode(text).byteLength)),
                        Match.orElse((value) => Option.map(encodeJsonOption(value), (json) => utf8Encoder.encode(json).byteLength)),
                    ),
                ),
                Option.getOrElse(() => 0),
            ),
        ]);

    static readonly isWithinRecommendedWireSize = (event: CloudEvent): boolean => CloudEvent.estimateWireSize(event) <= MAX_RECOMMENDED_WIRE_SIZE;

    // --- [CONSTRUCTORS]

    static readonly make = <U = unknown>(input: CloudEventInput<U>): Result.Result<CloudEvent<U>, CloudEventError> =>
        Result.gen(function* () {
            const specversion = input.specversion ?? SPEC_VERSION;
            yield* specversion === SPEC_VERSION ? Result.void : Result.fail(CloudEventError.unsupportedSpecVersion(specversion, SPEC_VERSION)());
            yield* isValidNonEmptyCeString(input.id) ? Result.void : failInvalidAttr('id', 'must be a non-empty valid CloudEvents string');
            yield* CloudEvent.isValidUriReference(input.source) ? Result.void : failInvalidAttr('source', 'must be a non-empty RFC 3986 URI-reference');
            yield* isValidNonEmptyCeString(input.type) ? Result.void : failInvalidAttr('type', 'must be a non-empty valid CloudEvents string');
            yield* input.datacontenttype === undefined || isValidDataContentType(input.datacontenttype) ? Result.void : failInvalidAttr('datacontenttype', 'must be a non-empty valid RFC 2046 media type string');
            yield* input.dataschema === undefined || CloudEvent.isValidUri(input.dataschema) ? Result.void : failInvalidAttr('dataschema', 'must be a valid RFC 3986 absolute URI');
            yield* input.subject === undefined || isValidNonEmptyCeString(input.subject) ? Result.void : failInvalidAttr('subject', 'must be a non-empty valid CloudEvents string');
            yield* input.time === undefined || (DateTime.isDateTime(input.time) && DateTime.isUtc(input.time)) ? Result.void : failInvalidAttr('time', 'must be a UTC DateTime');
            const extensions = input.extensions === undefined ? {} : yield* validateExtensions(input.extensions);
            return new CloudEvent<U>({
                specversion: SPEC_VERSION,
                id: input.id,
                source: input.source,
                type: input.type,
                datacontenttype: input.datacontenttype,
                dataschema: input.dataschema,
                subject: input.subject,
                time: input.time,
                extensions,
                data: Option.fromUndefinedOr(input.data),
            });
        });

    static readonly create = Effect.fnUntraced(function* <U = unknown>(input: CloudEventCreateInput<U>) {
        const id = input.id ?? (yield* SecureRandom.SecureRandom.use((random) => random.uuidV7()));
        const time = input.time ?? (yield* DateTime.now);
        return yield* Effect.fromResult(CloudEvent.make({ ...input, id, time }));
    });

    // --- [FIELDS]

    readonly [TYPE_ID]: typeof TYPE_ID = TYPE_ID;
    readonly specversion: typeof SPEC_VERSION;
    readonly id: string;
    readonly source: string;
    readonly type: string;
    readonly datacontenttype: string | undefined;
    readonly dataschema: string | undefined;
    readonly subject: string | undefined;
    readonly time: DateTime.Utc | undefined;
    readonly extensions: Record.ReadonlyRecord<string, (typeof CloudEvent.CeAttributeValue)['Type']>;
    readonly #data: Option.Option<T>;

    private constructor(fields: Pick<CloudEvent, Exclude<keyof CloudEventInput, 'data'>> & { readonly data: Option.Option<T> }) {
        this.specversion = fields.specversion;
        this.id = fields.id;
        this.source = fields.source;
        this.type = fields.type;
        this.datacontenttype = fields.datacontenttype;
        this.dataschema = fields.dataschema;
        this.subject = fields.subject;
        this.time = fields.time;
        this.extensions = fields.extensions;
        this.#data = fields.data;
    }

    // --- [ACCESSORS]

    get hasData(): boolean {
        return Option.isSome(this.#data);
    }

    get data(): T | undefined {
        return Option.getOrUndefined(this.#data);
    }

    get dataOption(): Option.Option<T> {
        return this.#data;
    }

    extension(name: string) {
        return Record.get(this.extensions, name);
    }

    // --- [TRANSITIONS]

    withExtensions(additions: CloudEvent['extensions']): Result.Result<CloudEvent<T>, CloudEventError> {
        return Result.map(validateExtensions(additions), (validated) => this.#with(this.#data, { extensions: { ...this.extensions, ...validated } }));
    }

    withoutExtensions(names: readonly string[]): CloudEvent<T> {
        const drop = new Set(names);
        return this.#with(this.#data, { extensions: Record.filter(this.extensions, (_, key) => !drop.has(key)) });
    }

    withData<U>(data: U, datacontenttype?: string): Result.Result<CloudEvent<U>, CloudEventError> {
        return datacontenttype !== undefined && !isValidDataContentType(datacontenttype) ? Result.fail(CloudEventError.invalidAttribute('datacontenttype', 'must be a non-empty valid RFC 2046 media type string')()) : Result.succeed(this.#with<U>(Option.fromUndefinedOr(data), { datacontenttype }));
    }

    withoutData(): CloudEvent<never> {
        return this.#with<never>(Option.none());
    }

    #with<U>(data: Option.Option<U>, overrides: { readonly datacontenttype?: CloudEvent['datacontenttype']; readonly extensions?: CloudEvent['extensions'] | undefined } = {}): CloudEvent<U> {
        return new CloudEvent<U>({
            specversion: this.specversion,
            id: this.id,
            source: this.source,
            type: this.type,
            datacontenttype: overrides.datacontenttype ?? this.datacontenttype,
            dataschema: this.dataschema,
            subject: this.subject,
            time: this.time,
            extensions: overrides.extensions ?? this.extensions,
            data,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValidNonEmptyCeString = Schema.is(CloudEvent.CeNonEmptyString);
const encodeJsonOption = Schema.encodeUnknownOption(Schema.fromJsonString(Schema.Unknown));

const isValidDataContentType = (value: string): boolean => CloudEvent.isValidCeString(value) && MEDIA_TYPE_PATTERN.test(CloudEvent.mediaTypeEssence(value));

const failInvalidAttr = (attribute: string, detail: string) => Result.fail(CloudEventError.invalidAttribute(attribute, detail)());

const validateExtensions = (extensions: CloudEvent['extensions']) =>
    Result.all(
        Record.map(extensions, (value, key) =>
            Match.value({ key, value }).pipe(
                Match.when({ key: (name) => !CloudEvent.isValidAttributeName(name) }, () => Result.fail(CloudEventError.invalidAttribute(key, 'extension attribute name must match ^[a-z0-9]+$ and not be data')())),
                Match.when({ key: (name) => STANDARD_ATTRIBUTES.has(name) }, () => Result.fail(CloudEventError.invalidAttribute(key, 'standard context attribute cannot be passed in extensions')())),
                Match.when({ value: (entry) => !CloudEvent.isValidAttributeValue(entry) }, () => Result.fail(CloudEventError.invalidAttribute(key, 'extension value must be a valid CloudEvents attribute type')())),
                Match.orElse(() => Result.succeed(value)),
            ),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEvent };
