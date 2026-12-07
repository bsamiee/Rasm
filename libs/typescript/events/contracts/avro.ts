import { AVRO_TYPE, AvroDeserializer, type AvroSerdeConfig, AvroSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import avro, { type Type } from 'avsc';
import { Array, Effect, Match, Option, Predicate, Record, Result, Schema, type SchemaAST, SchemaIssue } from 'effect';
import { ContractError } from '#/error';
import { ConfluentSerde } from '#/serde';
import { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

type AvroSchemaInput = Parameters<typeof Type.forSchema>[0] | string;

type AvroOptions<S extends Schema.Top = Schema.Unknown> = ConfluentSerde['registerOptions'] &
    ConfluentSerde['codecOptions'] & {
        readonly avroOptions?: AvroSerdeConfig;
        readonly writerSchema?: AvroSchemaInput;
        readonly resolverOptions?: Parameters<Type['createResolver']>[1];
        readonly domainSchema?: S;
        readonly parseOptions?: SchemaAST.ParseOptions;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const decodeAvroJson = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Union([Schema.String, Schema.ObjectKeyword])));

const decodeRecordHeader = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ type: Schema.Literal('record'), name: Schema.NonEmptyString, namespace: Schema.optionalKey(Schema.NonEmptyString) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecordObject = (value: unknown): value is Record.ReadonlyRecord<string, unknown> =>
    Predicate.isObject(value) &&
    Match.value(Object.getPrototypeOf(value)).pipe(
        Match.whenOr(null, Object.prototype, () => true),
        Match.when(Predicate.isObject, (proto) => {
            const ctor = Predicate.hasProperty(proto, 'constructor') ? proto.constructor : undefined;
            const isTypedRecord = Predicate.isFunction(ctor) && Predicate.hasProperty(ctor, 'type') && avro.Type.isType(ctor.type);
            const isBranch = Predicate.isFunction(ctor) && ctor.name === 'Branch$' && Predicate.hasProperty(proto, 'unwrap') && Predicate.isFunction(proto.unwrap);
            const isPlainSubclass = Object.getPrototypeOf(proto) === Object.prototype && Object.getOwnPropertyNames(proto).length === 1 && Object.getOwnPropertySymbols(proto).length === 0;
            return isTypedRecord || isBranch || isPlainSubclass;
        }),
        Match.orElse(() => false),
    );

const mapBytes = (value: unknown, onBytes: (bytes: Uint8Array) => Uint8Array): unknown =>
    Match.value(value).pipe(
        Match.when(Predicate.isUint8Array, onBytes),
        Match.when(globalThis.Array.isArray, (items) => items.map((item) => mapBytes(item, onBytes))),
        Match.when(isRecordObject, (record) => Record.map(record, (entry) => mapBytes(entry, onBytes))),
        Match.orElse(() => value),
    );

const parseType = (input: AvroSchemaInput, options?: AvroOptions['avroOptions']): Type => {
    const resolved = { omitRecordMethods: true, ...options };
    const parsed: unknown = Predicate.isString(input) ? avro.parse(input, resolved) : avro.Type.forSchema(input, resolved);
    return Option.getOrThrow(Option.liftPredicate(parsed, (candidate) => candidate instanceof avro.Type));
};

const toSchemaInfo = (input: AvroSchemaInput, options: ConfluentSerde['registerOptions'] & Pick<AvroOptions, 'avroOptions'> = {}): Result.Result<SchemaInfo, ContractError> =>
    Result.try({
        try: () => {
            const idl = Predicate.isString(input) && Option.isNone(decodeAvroJson(input));
            const parsed = idl || !Array.isReadonlyArrayNonEmpty(options.references ?? []) ? parseType(input, options.avroOptions) : input;
            return idl ? parsed : input;
        },
        catch: ContractError.fromForeign(AVRO_TYPE),
    }).pipe(Result.flatMap((source) => ConfluentSerde.buildSchemaInfo(source, AVRO_TYPE, options)));

const schema = <S extends Schema.Top = Schema.Unknown>(input: AvroSchemaInput, options: Pick<AvroOptions<S>, 'avroOptions' | 'writerSchema' | 'resolverOptions' | 'domainSchema'> = {}): Schema.Codec<S['Type'], Uint8Array, S['DecodingServices'], S['EncodingServices']> => {
    const reader = parseType(input, options.avroOptions);
    const resolver = Option.fromUndefinedOr(options.writerSchema).pipe(
        Option.map((writer) => parseType(writer, options.avroOptions)),
        Option.filter((writer) => !reader.equals(writer)),
        Option.map((writer) => reader.createResolver(writer, options.resolverOptions)),
        Option.getOrUndefined,
    );
    const binary = Schema.Uint8Array.pipe(
        Schema.decodeTo(Schema.Unknown, {
            decode: ConfluentSerde.tryTransform((bytes: Uint8Array): unknown => mapBytes(reader.fromBuffer(WireFormat.toBuffer(bytes), resolver), WireFormat.fromBuffer)),
            encode: ConfluentSerde.tryTransform((value: unknown) => {
                const message = mapBytes(value, WireFormat.toBuffer);
                reader.isValid(message, {
                    errorHook: (path, invalid, type) => {
                        throw new Schema.SchemaError(new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ expected: type.toString() }, invalid)));
                    },
                });
                return WireFormat.fromBuffer(reader.toBuffer(message));
            }),
        }),
    );
    return options.domainSchema === undefined ? binary : binary.pipe(Schema.decodeTo(options.domainSchema));
};

const register = (subject: string, input: AvroSchemaInput, options?: AvroOptions) => ConfluentSerde.register(subject, () => toSchemaInfo(input, options), options);

const codec = Effect.fnUntraced(function* <S extends Schema.Top = Schema.Unknown>(input: AvroSchemaInput, options: Omit<AvroOptions<S>, 'writerSchema' | 'resolverOptions'> = {}) {
    const schemaInfo = yield* Effect.fromResult(toSchemaInfo(input, options));
    const domain = Option.fromUndefinedOr(options.domainSchema);
    return yield* ConfluentSerde.codec({
        options,
        recordName: decodeRecordHeader(schemaInfo.schema).pipe(
            Option.map(({ name, namespace }) => (namespace === undefined || name.includes('.') ? name : `${namespace}.${name}`)),
            Option.getOrUndefined,
        ),
        schemaInfo,
        Serializer: AvroSerializer,
        Deserializer: AvroDeserializer,
        config: { omitRecordMethods: true, ...options.avroOptions },
        toMessage: (value: S['Type'], topic) =>
            Option.match(domain, {
                onNone: () => Effect.succeed<unknown>(value),
                onSome: (domainSchema) => Effect.mapError(Schema.encodeEffect(domainSchema)(value, options.parseOptions), ContractError.fromForeign(topic)),
            }).pipe(Effect.map((encoded) => mapBytes(encoded, WireFormat.toBuffer))),
        fromMessage: (message, topic): Effect.Effect<S['Type'], ContractError, S['DecodingServices']> =>
            Option.match(domain, {
                onNone: () => Effect.succeed(mapBytes(message, WireFormat.fromBuffer)),
                onSome: (domainSchema) => Effect.mapError(Schema.decodeUnknownEffect(domainSchema)(mapBytes(message, WireFormat.fromBuffer), options.parseOptions), ContractError.fromForeign(topic)),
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
