import {
    type BinaryReadOptions,
    type BinaryWriteOptions,
    create,
    createFileRegistry,
    createMutableRegistry,
    type DescFile,
    type DescMessage,
    type FileRegistry,
    fromBinary,
    fromJson,
    isMessage,
    type JsonReadOptions,
    type JsonWriteOptions,
    type MessageShape,
    type MessageValidType,
    type Registry,
    toBinary,
    toJson,
} from '@bufbuild/protobuf';
import type { Path } from '@bufbuild/protobuf/reflect';
import { FileDescriptorProtoSchema, FileDescriptorSetSchema } from '@bufbuild/protobuf/wkt';
import { createValidator, type Validator, type ValidatorOptions } from '@bufbuild/protovalidate';
import { PROTOBUF_TYPE, ProtobufDeserializer, ProtobufSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import { Array, Effect, Match, Option, Predicate, Result, Schema, String } from 'effect';
import { Base64 } from 'effect/encoding';
import { ContractError } from '#/error';
import { ConfluentSerde } from '#/serde';

// --- [TYPES] ---------------------------------------------------------------------------

type ProtobufOptions = ConfluentSerde['registerOptions'] &
    ConfluentSerde['codecOptions'] & {
        readonly validate?: boolean;
        readonly validator?: Validator;
        readonly validatorOptions?: ValidatorOptions;
        readonly registryInputs?: readonly Parameters<typeof createMutableRegistry>[number][];
        readonly binaryReadOptions?: Partial<BinaryReadOptions>;
        readonly binaryWriteOptions?: Partial<BinaryWriteOptions>;
        readonly jsonReadOptions?: Partial<JsonReadOptions>;
        readonly jsonWriteOptions?: Partial<JsonWriteOptions>;
    };

// --- [OPERATIONS] ----------------------------------------------------------------------

const filesOf = (file: DescFile): readonly DescFile[] => [file, ...file.dependencies.flatMap(filesOf)];

const registryOf = (descMessage: DescMessage, { registryInputs = [] }: ProtobufOptions, extra?: Registry) => createMutableRegistry(...new Set(filesOf(descMessage.file)), ...registryInputs, ...Array.fromNullishOr(extra));

const validatorOf = (descMessage: DescMessage, options: ProtobufOptions): Validator => options.validator ?? createValidator({ ...options.validatorOptions, registry: registryOf(descMessage, options, options.validatorOptions?.registry) });

const validatorWhen = (descMessage: DescMessage, options: ProtobufOptions): Option.Option<Validator> =>
    Option.map(
        Option.liftPredicate(options, ({ validate, validator }) => validate === true || validator !== undefined),
        (enabled) => validatorOf(descMessage, enabled),
    );

const pathKeys = Match.type<Path[number]>().pipe(
    Match.discriminatorsExhaustive('kind')({
        field: (segment): readonly PropertyKey[] => (segment.oneof === undefined ? [segment.localName] : [segment.oneof.localName, 'value']),
        oneof: (segment): readonly PropertyKey[] => [segment.localName],
        list_sub: (segment): readonly PropertyKey[] => [segment.index],
        map_sub: (segment): readonly PropertyKey[] => [Predicate.isString(segment.key) || Predicate.isNumber(segment.key) ? segment.key : `${segment.key}`],
        extension: (segment): readonly PropertyKey[] => [`[${segment.typeName}]`],
    }),
);

const validateWith = <Desc extends DescMessage>(validator: Validator, descMessage: Desc, value: MessageShape<Desc>, subject: string): Effect.Effect<MessageValidType<Desc>, ContractError> =>
    Match.value(validator.validate(descMessage, value)).pipe(
        Match.discriminatorsExhaustive('kind')({
            valid: ({ message }) => Effect.succeed(message),
            invalid: ({ error, violations }) => {
                const ruleIds = Array.dedupe(violations.map(({ ruleId }) => ruleId).filter(String.isNonEmpty));
                return ContractError.of({ _tag: 'RuleViolation', ruleName: ruleIds.length === 1 ? ruleIds[0] : undefined }, subject)(error);
            },
            error: ({ error }) => ContractError.of({ _tag: 'Configuration' }, subject)(error),
        }),
    );

const message = <Desc extends DescMessage>(descMessage: Desc, options: ProtobufOptions = {}): Schema.Codec<MessageShape<Desc>> => {
    const base = Schema.declare((value): value is MessageShape<Desc> => isMessage(value, descMessage), { identifier: descMessage.typeName });
    return Option.match(validatorWhen(descMessage, options), {
        onNone: () => base,
        onSome: (validator) =>
            base.check(
                Schema.makeFilter((value) =>
                    Match.value(validator.validate(descMessage, value)).pipe(
                        Match.discriminatorsExhaustive('kind')({
                            valid: () => undefined,
                            invalid: ({ error, violations }) => (Array.isReadonlyArrayNonEmpty(violations) ? violations.map(({ field, message: text, ruleId }): Schema.FilterIssue => ({ path: field.flatMap(pathKeys), issue: String.isNonEmpty(ruleId) ? `${text} [${ruleId}]` : text })) : error.message),
                            error: ({ error }) => error.message,
                        }),
                    ),
                ),
            ),
    });
};

const schema = <Desc extends DescMessage>(descMessage: Desc, options: ProtobufOptions = {}): Schema.Codec<MessageShape<Desc>, Uint8Array> =>
    Schema.Uint8Array.pipe(
        Schema.decodeTo(message(descMessage, options), {
            decode: ConfluentSerde.tryTransform((bytes: Uint8Array) => fromBinary(descMessage, bytes, options.binaryReadOptions)),
            encode: ConfluentSerde.tryTransform((value: MessageShape<Desc>) => toBinary(descMessage, value, options.binaryWriteOptions)),
        }),
    );

const json = <Desc extends DescMessage>(descMessage: Desc, options: ProtobufOptions = {}): Schema.Codec<MessageShape<Desc>, Schema.MutableJson> => {
    const read = { ...options.jsonReadOptions, registry: registryOf(descMessage, options, options.jsonReadOptions?.registry) };
    const write = { ...options.jsonWriteOptions, registry: registryOf(descMessage, options, options.jsonWriteOptions?.registry) };
    return Schema.MutableJson.pipe(
        Schema.decodeTo(message(descMessage, options), {
            decode: ConfluentSerde.tryTransform((raw: Schema.MutableJson) => fromJson(descMessage, raw, read)),
            encode: ConfluentSerde.tryTransform((value: MessageShape<Desc>): Schema.MutableJson => toJson(descMessage, value, write)),
        }),
    );
};

const fileRegistry: Schema.Codec<FileRegistry, Uint8Array> = Schema.Uint8Array.pipe(
    Schema.decodeTo(
        Schema.declare((value): value is FileRegistry => Predicate.hasProperty(value, 'files') && Predicate.hasProperty(value, 'getFile'), { identifier: 'FileRegistry' }),
        {
            decode: ConfluentSerde.tryTransform((bytes: Uint8Array) => createFileRegistry(fromBinary(FileDescriptorSetSchema, bytes))),
            encode: ConfluentSerde.tryTransform((registry: FileRegistry) =>
                toBinary(
                    FileDescriptorSetSchema,
                    create(FileDescriptorSetSchema, {
                        file: Iterator.from(registry.files)
                            .map(({ proto }) => proto)
                            .toArray(),
                    }),
                ),
            ),
        },
    ),
);

const toSchemaInfo = (descriptor: DescMessage | DescFile, options?: ConfluentSerde['registerOptions']): Result.Result<SchemaInfo, ContractError> =>
    ConfluentSerde.buildSchemaInfo(Base64.encode(toBinary(FileDescriptorProtoSchema, (descriptor.kind === 'file' ? descriptor : descriptor.file).proto)), PROTOBUF_TYPE, options);

const register = (subject: string, descriptor: DescMessage | DescFile, options?: ConfluentSerde['registerOptions']) => ConfluentSerde.register(subject, () => toSchemaInfo(descriptor, options), options);

const validate = Effect.fnUntraced(function* <Desc extends DescMessage>(descMessage: Desc, value: MessageShape<Desc>, options: ProtobufOptions = {}) {
    const validator = yield* Effect.try({ try: () => validatorOf(descMessage, options), catch: ContractError.of({ _tag: 'Configuration' }, descMessage.typeName) });
    return yield* validateWith(validator, descMessage, value, descMessage.typeName);
});

const codec = Effect.fnUntraced(function* <Desc extends DescMessage>(descMessage: Desc, options: ProtobufOptions = {}) {
    const validator = yield* Effect.try({ try: () => validatorWhen(descMessage, options), catch: ContractError.of({ _tag: 'Configuration' }, descMessage.typeName) });
    const check = (value: MessageShape<Desc>, topic: string) => Option.match(validator, { onNone: () => Effect.succeed(value), onSome: (enabled) => Effect.as(validateWith(enabled, descMessage, value, topic), value) });
    return yield* ConfluentSerde.codec({
        options,
        recordName: descMessage.typeName,
        Serializer: ProtobufSerializer,
        Deserializer: ProtobufDeserializer,
        config: { registry: registryOf(descMessage, options) },
        toMessage: check,
        fromMessage: (decoded, topic) =>
            Result.liftPredicate(
                decoded,
                (candidate) => isMessage(candidate, descMessage),
                () => ContractError.of({ _tag: 'Serialization' }, topic)(),
            ).pipe(
                Effect.fromResult,
                Effect.flatMap((valid) => check(valid, topic)),
            ),
    });
});

const ProtobufContract = {
    validate,
    message,
    schema,
    json,
    fileRegistry,
    toSchemaInfo,
    register,
    codec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufContract };
