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
    type MutableRegistry,
    type Registry,
    toBinary,
    toJson,
} from '@bufbuild/protobuf';
import type { Path } from '@bufbuild/protobuf/reflect';
import { FileDescriptorProtoSchema, FileDescriptorSetSchema } from '@bufbuild/protobuf/wkt';
import { createValidator, type ValidationResult, type Validator, type ValidatorOptions } from '@bufbuild/protovalidate';
import { PROTOBUF_TYPE, ProtobufDeserializer, ProtobufSerializer, type SchemaInfo } from '@confluentinc/schemaregistry';
import { Array, Match, Predicate, Schema, String, UndefinedOr } from 'effect';
import { SchemaFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

class ProtobufSchemaFormat<Desc extends DescMessage> extends SchemaFormat<MessageShape<Desc>> {
    static readonly FileRegistry: Schema.Codec<FileRegistry, Uint8Array> = Schema.Uint8Array.pipe(
        Schema.decodeTo(
            Schema.declare((value): value is FileRegistry => Predicate.hasProperty(value, 'files') && Predicate.hasProperty(value, 'getFile'), { identifier: 'FileRegistry' }),
            {
                decode: SchemaFormat.attempt((bytes: Uint8Array) => createFileRegistry(fromBinary(FileDescriptorSetSchema, bytes))),
                encode: SchemaFormat.attempt((registry: FileRegistry) => toBinary(FileDescriptorSetSchema, create(FileDescriptorSetSchema, { file: Array.fromIterable(registry.files).map(({ proto }) => proto) }))),
            },
        ),
    );

    readonly #descriptor: Desc;
    readonly #registry: MutableRegistry;

    constructor(descriptor: Desc, { validator, registry: known, ...registration }: Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'> & { readonly validator?: Validator | ValidatorOptions; readonly registry?: Registry } = {}) {
        const registry = createMutableRegistry(...new Set(filesOf(descriptor.file)), ...Array.fromNullishOr(known));
        const declared = Schema.declare((value): value is MessageShape<Desc> => isMessage(value, descriptor), { identifier: descriptor.typeName });
        super({
            message: UndefinedOr.match(validator, {
                onUndefined: () => declared,
                onDefined: (given) => {
                    const checker = 'validate' in given ? given : createValidator({ registry, ...given });
                    return declared.check(Schema.makeFilter((value) => violations(checker.validate(descriptor, value))));
                },
            }),
            info: { ...registration, schemaType: PROTOBUF_TYPE, schema: toBinary(FileDescriptorProtoSchema, descriptor.file.proto).toBase64() },
            Serializer: ProtobufSerializer,
            Deserializer: ProtobufDeserializer,
            config: { registry, useSchemaId: undefined },
        });
        this.#descriptor = descriptor;
        this.#registry = registry;
    }

    binary({ read, write }: { readonly read?: Partial<BinaryReadOptions>; readonly write?: Partial<BinaryWriteOptions> } = {}): Schema.Codec<MessageShape<Desc>, Uint8Array> {
        return Schema.Uint8Array.pipe(Schema.decodeTo(Schema.toType(this.message), { decode: SchemaFormat.attempt((bytes: Uint8Array) => fromBinary(this.#descriptor, bytes, read)), encode: SchemaFormat.attempt((value: MessageShape<Desc>) => toBinary(this.#descriptor, value, write)) }));
    }

    json({ read, write }: { readonly read?: Partial<JsonReadOptions>; readonly write?: Partial<JsonWriteOptions> } = {}): Schema.Codec<MessageShape<Desc>, Schema.MutableJson> {
        return Schema.MutableJson.pipe(
            Schema.decodeTo(Schema.toType(this.message), {
                decode: SchemaFormat.attempt((value: Schema.MutableJson) => fromJson(this.#descriptor, value, { registry: this.#registry, ...read })),
                encode: SchemaFormat.attempt((value: MessageShape<Desc>): Schema.MutableJson => toJson(this.#descriptor, value, { registry: this.#registry, ...write })),
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const filesOf = (file: DescFile): readonly DescFile[] => [file, ...file.dependencies.flatMap(filesOf)];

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

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufSchemaFormat };
