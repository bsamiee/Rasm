import { AVRO_TYPE, AvroDeserializer, AvroSerializer } from '@confluentinc/schemaregistry';
import avro, { type Type } from 'avsc';
import { Effect, Match, Option, Predicate, Record, Result, Schema, type SchemaAST, SchemaGetter, SchemaIssue, String } from 'effect';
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
const JsonString = Schema.fromJsonString(Schema.Unknown);
const decodeJsonString = Schema.decodeUnknownResult(JsonString);
const encodeJsonResult = Schema.encodeUnknownResult(JsonString);
const encodeJsonString = (value: unknown): string => Result.getOrThrow(encodeJsonResult(value));
const decodeRecordHeader = Schema.decodeUnknownOption(
    Schema.Struct({
        type: Schema.Literal('record'),
        name: Schema.NonEmptyString,
        namespace: Schema.optionalKey(Schema.NonEmptyString),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAvroRecordPrototype = (proto: unknown): boolean =>
    Match.value(proto).pipe(
        Match.whenOr(null, Object.prototype, () => true),
        Match.when(Predicate.isObject, (objectProto) => {
            const ctor = Predicate.hasProperty(objectProto, 'constructor') ? objectProto.constructor : undefined;
            const isTypedRecord = Predicate.isFunction(ctor) && Predicate.hasProperty(ctor, 'type') && avro.Type.isType(ctor.type);
            const isBranchRecord = Predicate.isFunction(ctor) && ctor.name === 'Branch$' && Predicate.hasProperty(objectProto, 'unwrap') && Predicate.isFunction(objectProto.unwrap);
            const isPlainSubclass = Object.getPrototypeOf(objectProto) === Object.prototype && Object.getOwnPropertyNames(objectProto).length === 1 && Object.getOwnPropertySymbols(objectProto).length === 0;
            return isTypedRecord || isBranchRecord || isPlainSubclass;
        }),
        Match.orElse(() => false),
    );

const isAvroRecordObject = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && !Array.isArray(value) && !(value instanceof Uint8Array) && isAvroRecordPrototype(Object.getPrototypeOf(value));

const mapBinaryLeaves = (value: unknown, onBytes: (bytes: Uint8Array) => Uint8Array): unknown =>
    Match.value(value).pipe(
        Match.when(Predicate.isUint8Array, onBytes),
        Match.when(Array.isArray, (items) => items.map((item) => mapBinaryLeaves(item, onBytes))),
        Match.when(isAvroRecordObject, (record) => Record.map(record, (entry) => mapBinaryLeaves(entry, onBytes))),
        Match.orElse(() => value),
    );

const coerceUint8ArrayToBuffer = (value: unknown): unknown => mapBinaryLeaves(value, ConfluentSerde.toBuffer);

const coerceBufferToUint8Array = (value: unknown): unknown => mapBinaryLeaves(value, ConfluentSerde.fromBuffer);

const isAvroType = (value: unknown): value is Type => value instanceof avro.Type;

const parseAvroString = (source: string, options: AvroForSchemaOptions): Type => {
    const parsed: unknown = avro.parse(source, options);
    return Option.liftPredicate(parsed, isAvroType).pipe(
        Option.match({
            onSome: (type) => type,
            onNone: () => {
                throw new Error('Avro schema string did not parse into an Avro Type');
            },
        }),
    );
};

const parseAvroType = (input: AvroSchemaInput, options?: AvroForSchemaOptions): Type => {
    const mergedOptions: AvroForSchemaOptions = { omitRecordMethods: true, ...options };
    return Option.liftPredicate(input, isAvroType).pipe(
        Option.match({
            onSome: (type) => type,
            onNone: () => (Predicate.isString(input) ? parseAvroString(input, mergedOptions) : avro.Type.forSchema(input, mergedOptions)),
        }),
    );
};

const readRecordName = (value: unknown): string | undefined =>
    decodeRecordHeader(value).pipe(
        Option.map(({ name, namespace }) => (namespace !== undefined && !name.includes('.') ? `${namespace}.${name}` : name)),
        Option.getOrUndefined,
    );

const extractTypeName = (type: Type): string | undefined => (type.typeName === 'record' && type.name !== undefined && String.isNonEmpty(type.name) ? type.name : undefined);

const extractRecordName = (input: AvroSchemaInput, options?: AvroForSchemaOptions): string | undefined =>
    Option.liftPredicate(input, isAvroType).pipe(
        Option.match({
            onSome: extractTypeName,
            onNone: () =>
                Predicate.isString(input)
                    ? Result.match(decodeJsonString(input), {
                          onSuccess: readRecordName,
                          onFailure: () => extractTypeName(parseAvroType(input, options)),
                      })
                    : readRecordName(input),
        }),
    );

const getEvolutionResolver = (readerType: Type, writerType: Type, options?: AvroCreateResolverOptions): ReturnType<Type['createResolver']> | undefined => {
    const resolve = () => {
        const cacheKey = `${options?.ignoreNamespaces === true ? '1' : '0'}:${encodeJsonString(writerType.schema({ exportAttrs: true }))}`;
        return resolverCache.getOrInsertComputed(readerType, () => new Map()).getOrInsertComputed(cacheKey, () => readerType.createResolver(writerType, options));
    };
    return readerType.equals(writerType) ? undefined : resolve();
};

const toSchemaInfo = (input: AvroSchemaInput, options?: AvroRegisterOptions): ConfluentSerde['schemaInfo'] => {
    const hasReferences = options?.references !== undefined && options.references.length > 0;
    const validate = (raw: AvroSchemaInput, skip: boolean) => (skip ? undefined : parseAvroType(raw, options?.avroOptions));
    return Match.value(input).pipe(
        Match.when(Predicate.isString, (source) => {
            const buildParsed = () => ConfluentSerde.buildSchemaInfo(encodeJsonString(parseAvroType(source, options?.avroOptions)), AVRO_TYPE, options);
            const buildRaw = () => {
                validate(source, hasReferences);
                return ConfluentSerde.buildSchemaInfo(source, AVRO_TYPE, options);
            };
            return source === 'null' || Result.isFailure(decodeJsonString(source)) ? buildParsed() : buildRaw();
        }),
        Match.orElse((definition) => {
            validate(definition, definition instanceof avro.Type || hasReferences);
            return ConfluentSerde.buildSchemaInfo(encodeJsonString(definition), AVRO_TYPE, options);
        }),
    );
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
                        return valid
                            ? ConfluentSerde.fromBuffer(readerType.toBuffer(coerced))
                            : (() => {
                                  throw new Error('invalid Avro value');
                              })();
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
            return decodeDomain === undefined ? coerced : yield* decodeDomain(coerced, opts.parseOptions).pipe(Effect.mapError(ContractError.fromForeign(subject)));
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
