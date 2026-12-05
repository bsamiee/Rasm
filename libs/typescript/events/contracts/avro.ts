import { AVRO_TYPE, AvroDeserializer, AvroSerializer } from '@confluentinc/schemaregistry';
import avro, { type Type } from 'avsc';
import { Effect, Option, Predicate, Record, Result, Schema, type SchemaAST, SchemaGetter, SchemaIssue, String } from 'effect';
import { ContractError } from '#/error';
import type { SchemaRegistry } from '#/registry';
import { ConfluentSerde } from '#/serde';
import type { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

type AvroSchemaInput = Parameters<typeof Type.forSchema>[0] | string;
type AvroForSchemaOptions = Parameters<typeof Type.forSchema>[1];
type AvroCreateResolverOptions = Parameters<Type['createResolver']>[1];

interface AvroSchemaOptions {
    readonly writerSchema?: AvroSchemaInput | undefined;
    readonly avroOptions?: AvroForSchemaOptions | undefined;
    readonly resolverOptions?: AvroCreateResolverOptions | undefined;
}

type AvroRegisterOptions = ConfluentSerde['registerOptions'] & {
    readonly avroOptions?: AvroForSchemaOptions | undefined;
};

type AvroCodecOptions<S extends Schema.Top = Schema.Unknown> = AvroRegisterOptions &
    ConfluentSerde['codecOptions'] & {
        readonly domainSchema?: S | undefined;
        readonly parseOptions?: SchemaAST.ParseOptions | undefined;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const resolverCache = new WeakMap<Type, Map<string, ReturnType<Type['createResolver']>>>();
const decodeJsonString = Schema.decodeUnknownResult(Schema.fromJsonString(Schema.Unknown));
const decodeRecordHeader = Schema.decodeUnknownOption(
    Schema.Struct({
        type: Schema.Literal('record'),
        name: Schema.NonEmptyString,
        namespace: Schema.optionalKey(Schema.NonEmptyString),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAvroRecordObject = (value: unknown): value is Readonly<Record<string, unknown>> => {
    if (!Predicate.isObject(value) || Array.isArray(value) || value instanceof Uint8Array) {
        return false;
    }
    const proto: unknown = Object.getPrototypeOf(value);
    if (proto === null || proto === Object.prototype) {
        return true;
    }
    if (!Predicate.isObject(proto)) {
        return false;
    }
    const ctor = Predicate.hasProperty(proto, 'constructor') ? proto.constructor : undefined;
    if (Predicate.isFunction(ctor) && Predicate.hasProperty(ctor, 'type') && avro.Type.isType(ctor.type)) {
        return true;
    }
    if (Predicate.isFunction(ctor) && ctor.name === 'Branch$' && Predicate.hasProperty(proto, 'unwrap') && Predicate.isFunction(proto.unwrap)) {
        return true;
    }
    return Object.getPrototypeOf(proto) === Object.prototype && Object.getOwnPropertyNames(proto).length === 1 && Object.getOwnPropertySymbols(proto).length === 0;
};

const mapBinaryLeaves = (value: unknown, onBytes: (bytes: Uint8Array) => Uint8Array): unknown => {
    if (value instanceof Uint8Array) {
        return onBytes(value);
    }
    if (Array.isArray(value)) {
        return value.map((item) => mapBinaryLeaves(item, onBytes));
    }
    if (isAvroRecordObject(value)) {
        return Record.map(value, (entry) => mapBinaryLeaves(entry, onBytes));
    }
    return value;
};

const coerceUint8ArrayToBuffer = (value: unknown): unknown => mapBinaryLeaves(value, ConfluentSerde.toBuffer);

const coerceBufferToUint8Array = (value: unknown): unknown => mapBinaryLeaves(value, ConfluentSerde.fromBuffer);

const parseAvroType = (input: AvroSchemaInput, options?: AvroForSchemaOptions): Type => {
    if (input instanceof avro.Type) {
        return input;
    }
    const mergedOptions: AvroForSchemaOptions = { omitRecordMethods: true, ...options };
    if (typeof input === 'string') {
        const parsed: unknown = avro.parse(input, mergedOptions);
        if (parsed instanceof avro.Type) {
            return parsed;
        }
        throw new Error('Avro schema string did not parse into an Avro Type');
    }
    return avro.Type.forSchema(input, mergedOptions);
};

const readRecordName = (value: unknown): string | undefined =>
    decodeRecordHeader(value).pipe(
        Option.map(({ name, namespace }) => (namespace !== undefined && !name.includes('.') ? `${namespace}.${name}` : name)),
        Option.getOrUndefined,
    );

const extractRecordName = (input: AvroSchemaInput, options?: AvroForSchemaOptions): string | undefined => {
    if (input instanceof avro.Type) {
        return input.typeName === 'record' && input.name !== undefined && String.isNonEmpty(input.name) ? input.name : undefined;
    }
    if (typeof input === 'string') {
        const decoded = decodeJsonString(input);
        if (Result.isSuccess(decoded)) {
            return readRecordName(decoded.success);
        }
        const parsed = parseAvroType(input, options);
        return parsed.typeName === 'record' && parsed.name !== undefined && String.isNonEmpty(parsed.name) ? parsed.name : undefined;
    }
    return readRecordName(input);
};

const getEvolutionResolver = (readerType: Type, writerType: Type, options?: AvroCreateResolverOptions): ReturnType<Type['createResolver']> | undefined => {
    if (readerType.equals(writerType)) {
        return undefined;
    }
    const cacheKey = `${options?.ignoreNamespaces === true ? '1' : '0'}:${JSON.stringify(writerType.schema({ exportAttrs: true }))}`;
    return resolverCache.getOrInsertComputed(readerType, () => new Map()).getOrInsertComputed(cacheKey, () => readerType.createResolver(writerType, options));
};

const toSchemaInfo = (input: AvroSchemaInput, options?: AvroRegisterOptions): ConfluentSerde['schemaInfo'] => {
    const hasReferences = options?.references !== undefined && options.references.length > 0;
    if (typeof input === 'string') {
        if (input === 'null' || Result.isFailure(decodeJsonString(input))) {
            return ConfluentSerde.buildSchemaInfo(JSON.stringify(parseAvroType(input, options?.avroOptions)), AVRO_TYPE, options);
        }
        if (!hasReferences) {
            parseAvroType(input, options?.avroOptions);
        }
        return ConfluentSerde.buildSchemaInfo(input, AVRO_TYPE, options);
    }
    if (!(input instanceof avro.Type) && !hasReferences) {
        parseAvroType(input, options?.avroOptions);
    }
    return ConfluentSerde.buildSchemaInfo(JSON.stringify(input), AVRO_TYPE, options);
};

const schema = <S extends Schema.Top = Schema.Unknown>(avroSchema: AvroSchemaInput, domainSchema?: S, options?: AvroSchemaOptions): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> => {
    const readerType = parseAvroType(avroSchema, options?.avroOptions);
    const writerType = options?.writerSchema === undefined ? undefined : parseAvroType(options.writerSchema, options.avroOptions);
    const resolver = writerType === undefined ? undefined : getEvolutionResolver(readerType, writerType, options?.resolverOptions);
    const binary = Schema.Uint8Array.pipe(
        Schema.decodeTo(Schema.Unknown, {
            decode: SchemaGetter.transformEffect((bytes, parseOptions) =>
                Effect.try({
                    try: (): unknown => coerceBufferToUint8Array(readerType.fromBuffer(ConfluentSerde.toBuffer(bytes), resolver)),
                    catch: (cause) => new SchemaIssue.InvalidValue({ message: Error.isError(cause) ? cause.message : 'failed to decode Avro payload' }, bytes, parseOptions),
                }),
            ),
            encode: SchemaGetter.transformEffect((value, parseOptions) =>
                Effect.try({
                    try: () => {
                        const coerced = coerceUint8ArrayToBuffer(value);
                        const valid = readerType.isValid(coerced, {
                            errorHook: (path, _val, expectedType) => {
                                throw new Error(`invalid Avro value at ${path.length > 0 ? path.join('.') : '$'}, expected ${expectedType.toString()}`);
                            },
                        });
                        if (!valid) {
                            throw new Error('invalid Avro value');
                        }
                        return ConfluentSerde.fromBuffer(readerType.toBuffer(coerced));
                    },
                    catch: (cause) => new SchemaIssue.InvalidValue({ message: Error.isError(cause) ? cause.message : 'failed to encode Avro payload' }, value, parseOptions),
                }),
            ),
        }),
    );
    return domainSchema === undefined ? binary : binary.pipe(Schema.decodeTo(domainSchema));
};

const register = (subject: string, avroSchema: AvroSchemaInput, options?: AvroRegisterOptions): Effect.Effect<ConfluentSerde['schemaMetadata'], ContractError, SchemaRegistry> => ConfluentSerde.register(subject, () => toSchemaInfo(avroSchema, options), options?.normalize);

const codec = Effect.fnUntraced(function* <S extends Schema.Top = Schema.Unknown>(avroSchema: AvroSchemaInput, options?: AvroCodecOptions<S>): Effect.fn.Return<WireFormat<S['Type'], ContractError, S['DecodingServices'] | S['EncodingServices']>, ContractError, SchemaRegistry> {
    const opts: AvroCodecOptions<S> = options ?? {};
    const { schemaInfo, recordName } = yield* Effect.try({
        try: () => ({
            schemaInfo: toSchemaInfo(avroSchema, opts),
            recordName: extractRecordName(avroSchema, opts.avroOptions),
        }),
        catch: ContractError.fromForeign('avro-codec'),
    });
    const avroSerdeExtra = {
        omitRecordMethods: true,
        ...opts.avroOptions,
    };
    const encodeDomain = opts.domainSchema === undefined ? undefined : Schema.encodeEffect(opts.domainSchema);
    const decodeDomain = opts.domainSchema === undefined ? undefined : Schema.decodeUnknownEffect(opts.domainSchema);
    return yield* ConfluentSerde.codec<S['Type'], S['DecodingServices'] | S['EncodingServices']>({
        subject: 'avro-codec',
        options: opts,
        recordName,
        explicitSchema: schemaInfo,
        createSerializer: ({ client, serdeType, config, ruleRegistry }) => new AvroSerializer(client, serdeType, { ...avroSerdeExtra, ...config }, ruleRegistry),
        createDeserializer: ({ client, serdeType, config, ruleRegistry }) => new AvroDeserializer(client, serdeType, { ...avroSerdeExtra, ...config }, ruleRegistry),
        prepareEncode: Effect.fnUntraced(function* (subject, value) {
            const prepared: unknown = encodeDomain === undefined ? value : yield* encodeDomain(value, opts.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(subject)));
            return coerceUint8ArrayToBuffer(prepared);
        }),
        finishDecode: Effect.fnUntraced(function* (subject, raw) {
            const coerced = coerceBufferToUint8Array(raw);
            if (decodeDomain === undefined) {
                return coerced;
            }
            return yield* decodeDomain(coerced, opts.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(subject)));
        }),
    });
});

const AvroContract = {
    toSchemaInfo,
    schema,
    register,
    codec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AvroContract };
