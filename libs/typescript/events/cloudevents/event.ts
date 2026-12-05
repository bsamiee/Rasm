import { DateTime, Effect, Match, Number, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, String, pipe } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CloudEventError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface CloudEventInput<T = unknown> {
    readonly specversion?: string | undefined;
    readonly id: string;
    readonly source: string;
    readonly type: string;
    readonly datacontenttype?: string | undefined;
    readonly dataschema?: string | undefined;
    readonly subject?: string | undefined;
    readonly time?: DateTime.Utc | undefined;
    readonly extensions?: Readonly<Record<string, CeAttributeValue>> | undefined;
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

const { uri: URI_PATTERN, uriReference: URI_REFERENCE_PATTERN } = (() => {
    const pchar = "(?:[A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-Fa-f]{2})";
    const pcharNoColon = "(?:[A-Za-z0-9._~!$&'()*+,;=@-]|%[0-9A-Fa-f]{2})";
    const userinfo = "(?:[A-Za-z0-9._~!$&'()*+,;=:-]|%[0-9A-Fa-f]{2})*";
    const ipLiteral = globalThis.String.raw`\[(?:[0-9A-Fa-f:.]+|[vV][0-9A-Fa-f]+\.[A-Za-z0-9._~!$&'()*+,;=:-]+)\]`;
    const regName = "(?:[A-Za-z0-9._~!$&'()*+,;=-]|%[0-9A-Fa-f]{2})*";
    const authority = `(?:${userinfo}@)?(?:${ipLiteral}|${regName})(?::\\d*)?`;
    const pathAbempty = `(?:/${pchar}*)*`;
    const pathAbsolute = `/(?:${pchar}+${pathAbempty})?`;
    const hierPart = `(?://${authority}${pathAbempty}|${pathAbsolute}|${pchar}+${pathAbempty}|)`;
    const relativePart = `(?://${authority}${pathAbempty}|${pathAbsolute}|${pcharNoColon}+${pathAbempty}|)`;
    const queryOrFragment = "(?:[A-Za-z0-9._~!$&'()*+,;=:@/?-]|%[0-9A-Fa-f]{2})*";
    const suffix = `(?:\\?${queryOrFragment})?(?:#${queryOrFragment})?`;
    const scheme = '[A-Za-z][A-Za-z0-9+.-]*';
    return {
        uri: new RegExp(`^${scheme}:${hierPart}${suffix}$`, 'u'),
        uriReference: new RegExp(`^(?:${scheme}:${hierPart}|${relativePart})${suffix}$`, 'u'),
    };
})();

// --- [MODELS] --------------------------------------------------------------------------

const CeString = Schema.String.check(
    Schema.makeFilter((value) => value.isWellFormed() && !DISALLOWED_CE_STRING.test(value), {
        title: 'CeString',
        expected: 'a valid CloudEvents Unicode string without C0/C1 controls, noncharacters, or lone surrogates',
    }),
);

const CeInt32 = Schema.Finite.check(Schema.isInt32());

const CeAttributeValue = Schema.Union([Schema.Boolean, CeInt32, CeString, Schema.Uint8Array, Schema.DateTimeUtc]);
type CeAttributeValue = typeof CeAttributeValue.Type;

class CloudEvent<T = unknown> {
    // --- [CONSTANTS]

    static readonly SPEC_VERSION = SPEC_VERSION;
    static readonly MAX_RECOMMENDED_WIRE_SIZE = MAX_RECOMMENDED_WIRE_SIZE;
    static readonly STANDARD_ATTRIBUTES = STANDARD_ATTRIBUTES;

    // --- [SCHEMAS]

    static readonly CeString = CeString;
    static readonly CeNonEmptyString = CeString.check(Schema.isNonEmpty());
    static readonly CeBoolean = Schema.Boolean;
    static readonly CeInt32 = CeInt32;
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
    static readonly CeAttributeValue = CeAttributeValue;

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
            if (hour > 23 || minute > 59 || second > 60 || offHour > 23 || offMin > 59) {
                return yield* Option.none();
            }
            const millisecond = groups['fraction'] === undefined ? 0 : globalThis.Number.parseInt(groups['fraction'].slice(0, 3).padEnd(3, '0'), 10);
            const base = yield* DateTime.make({ year, month, day, hour, minute, second: second === 60 ? 59 : second, millisecond });
            const parts = DateTime.toPartsUtc(base);
            if (parts.year !== year || parts.month !== month || parts.day !== day) {
                return yield* Option.none();
            }
            const delta = { hours: offHour, minutes: offMin };
            const shifted = groups['sign'] === '+' ? DateTime.subtract(base, delta) : DateTime.add(base, delta);
            if (second === 60) {
                const utc = DateTime.toPartsUtc(shifted);
                if (utc.hour !== 23 || utc.minute !== 59) {
                    return yield* Option.none();
                }
                return DateTime.add(shifted, { seconds: 1 });
            }
            return shifted;
        });

    static readonly formatTimestamp = DateTime.formatIso;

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
            if (specversion !== SPEC_VERSION) {
                return yield* Result.fail(CloudEventError.unsupportedSpecVersion(specversion, SPEC_VERSION)());
            }
            const failure = [
                { invalid: !isValidNonEmptyCeString(input.id), attribute: 'id', detail: 'must be a non-empty valid CloudEvents string' },
                { invalid: !CloudEvent.isValidUriReference(input.source), attribute: 'source', detail: 'must be a non-empty RFC 3986 URI-reference' },
                { invalid: !isValidNonEmptyCeString(input.type), attribute: 'type', detail: 'must be a non-empty valid CloudEvents string' },
                { invalid: input.datacontenttype !== undefined && !isValidDataContentType(input.datacontenttype), attribute: 'datacontenttype', detail: 'must be a non-empty valid RFC 2046 media type string' },
                { invalid: input.dataschema !== undefined && !CloudEvent.isValidUri(input.dataschema), attribute: 'dataschema', detail: 'must be a valid RFC 3986 absolute URI' },
                { invalid: input.subject !== undefined && !isValidNonEmptyCeString(input.subject), attribute: 'subject', detail: 'must be a non-empty valid CloudEvents string' },
                { invalid: input.time !== undefined && !(DateTime.isDateTime(input.time) && DateTime.isUtc(input.time)), attribute: 'time', detail: 'must be a UTC DateTime' },
            ].find(({ invalid }) => invalid);
            if (failure !== undefined) {
                return yield* Result.fail(CloudEventError.invalidAttribute(failure.attribute, failure.detail)());
            }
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
    readonly extensions: Readonly<Record<string, CeAttributeValue>>;
    readonly #data: Option.Option<T>;

    private constructor(fields: {
        readonly specversion: typeof SPEC_VERSION;
        readonly id: string;
        readonly source: string;
        readonly type: string;
        readonly datacontenttype: string | undefined;
        readonly dataschema: string | undefined;
        readonly subject: string | undefined;
        readonly time: DateTime.Utc | undefined;
        readonly extensions: Readonly<Record<string, CeAttributeValue>>;
        readonly data: Option.Option<T>;
    }) {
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

    extension(name: string): Option.Option<CeAttributeValue> {
        return Record.get(this.extensions, name);
    }

    // --- [TRANSITIONS]

    withExtensions(additions: Readonly<Record<string, CeAttributeValue>>): Result.Result<CloudEvent<T>, CloudEventError> {
        return Result.map(validateExtensions(additions), (validated) => this.#with(this.#data, { extensions: { ...this.extensions, ...validated } }));
    }

    withoutExtensions(names: readonly string[]): CloudEvent<T> {
        const drop = new Set(names);
        return this.#with(this.#data, { extensions: Record.filter(this.extensions, (_, key) => !drop.has(key)) });
    }

    withData<U>(data: U, datacontenttype?: string): Result.Result<CloudEvent<U>, CloudEventError> {
        if (datacontenttype !== undefined && !isValidDataContentType(datacontenttype)) {
            return Result.fail(CloudEventError.invalidAttribute('datacontenttype', 'must be a non-empty valid RFC 2046 media type string')());
        }
        return Result.succeed(this.#with<U>(Option.fromUndefinedOr(data), { datacontenttype }));
    }

    withoutData(): CloudEvent<never> {
        return this.#with<never>(Option.none());
    }

    #with<U>(data: Option.Option<U>, overrides: { readonly datacontenttype?: string | undefined; readonly extensions?: Readonly<Record<string, CeAttributeValue>> | undefined } = {}): CloudEvent<U> {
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

const validateExtensions = (extensions: Readonly<Record<string, CeAttributeValue>>): Result.Result<Readonly<Record<string, CeAttributeValue>>, CloudEventError> =>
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
