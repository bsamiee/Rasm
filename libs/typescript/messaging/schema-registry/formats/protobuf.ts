import { type BinaryReadOptions, type BinaryWriteOptions, create, createFileRegistry, createMutableRegistry, type DescFile, type DescMessage, type FileRegistry, fromBinary, fromJson, isMessage, type JsonReadOptions, type JsonWriteOptions, type MessageShape, type Registry, toBinary, toJson } from '@bufbuild/protobuf';
import type { Path } from '@bufbuild/protobuf/reflect';
import { FileDescriptorProtoSchema, FileDescriptorSetSchema } from '@bufbuild/protobuf/wkt';
import { createValidator, type ValidationResult, type Validator, type ValidatorOptions } from '@bufbuild/protovalidate';
import { PROTOBUF_TYPE, ProtobufDeserializer, ProtobufSerializer } from '@confluentinc/schemaregistry';
import { Array, Effect, Match, Option, Predicate, Schema, String } from 'effect';
import { SchemaRegistryError } from '#/errors';
import { ConfluentSerde } from '#/formats/serde';

// --- [TYPES] ---------------------------------------------------------------------------

type ProtobufOptions = ConfluentSerde & {
    readonly validator?: Validator | ValidatorOptions;
    readonly registry?: Registry;
    readonly binaryReadOptions?: Partial<BinaryReadOptions>;
    readonly binaryWriteOptions?: Partial<BinaryWriteOptions>;
    readonly jsonReadOptions?: Partial<JsonReadOptions>;
    readonly jsonWriteOptions?: Partial<JsonWriteOptions>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const filesOf = (file: DescFile): readonly DescFile[] => [file, ...file.dependencies.flatMap(filesOf)];

const registryOf = (descMessage: DescMessage, { registry }: ProtobufOptions, extra?: Registry) => createMutableRegistry(...new Set(filesOf(descMessage.file)), ...Array.fromNullishOr(registry), ...Array.fromNullishOr(extra));

const pathKeys = Match.type<Path[number]>().pipe(
    Match.discriminatorsExhaustive('kind')({
        field: (segment): readonly PropertyKey[] => (segment.oneof === undefined ? [segment.localName] : [segment.oneof.localName, 'value']),
        oneof: (segment): readonly PropertyKey[] => [segment.localName],
        list_sub: (segment): readonly PropertyKey[] => [segment.index],
        map_sub: (segment): readonly PropertyKey[] => [`${segment.key}`],
        extension: (segment): readonly PropertyKey[] => [`[${segment.typeName}]`],
    }),
);

const violations = Match.type<ValidationResult>().pipe(
    Match.discriminatorsExhaustive('kind')({
        valid: () => undefined,
        invalid: (result) => result.violations.map((violation): Schema.FilterIssue => ({ path: violation.field.flatMap(pathKeys), issue: String.isNonEmpty(violation.ruleId) ? `${violation.message} [${violation.ruleId}]` : violation.message })),
        error: (result) => result.error.message,
    }),
);

const message = <Desc extends DescMessage>(descMessage: Desc, options: ProtobufOptions = {}): Schema.Codec<MessageShape<Desc>> => {
    const declared = Schema.declare((value): value is MessageShape<Desc> => isMessage(value, descMessage), { identifier: descMessage.typeName });
    return Option.fromUndefinedOr(options.validator).pipe(
        Option.map(
            Match.type<Validator | ValidatorOptions>().pipe(
                Match.when({ validate: Predicate.isFunction }, (validator: Validator) => validator),
                Match.orElse((given) => createValidator({ ...given, registry: registryOf(descMessage, options, given.registry) })),
            ),
        ),
        Option.match({ onNone: () => declared, onSome: (validator) => declared.check(Schema.makeFilter((value) => violations(validator.validate(descMessage, value)))) }),
    );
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

const toSchemaInfo = (file: DescFile, options: ProtobufOptions = {}) => ConfluentSerde.toSchemaInfo(PROTOBUF_TYPE, Schema.Uint8ArrayFromBase64)(toBinary(FileDescriptorProtoSchema, file.proto), options);

const codec = <Desc extends DescMessage>(descMessage: Desc, options: ProtobufOptions = {}) =>
    Effect.try({ try: () => message(descMessage, options), catch: SchemaRegistryError.of({ _tag: 'Configuration' }, descMessage.typeName) }).pipe(
        Effect.flatMap((validated) =>
            ConfluentSerde.codec({
                message: validated,
                recordName: descMessage.typeName,
                Serializer: ProtobufSerializer,
                Deserializer: ProtobufDeserializer,
                options: { ...options, registry: registryOf(descMessage, options) },
            }),
        ),
    );

const ProtobufContract = {
    message,
    schema,
    json,
    fileRegistry,
    toSchemaInfo,
    codec,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufContract };
