import {
    type BinaryReadOptions,
    type BinaryWriteOptions,
    clone,
    create,
    createFileRegistry,
    createMutableRegistry,
    createRegistry,
    type DescFile,
    type DescMessage,
    type FileRegistry,
    fromBinary,
    fromJson,
    isMessage,
    type JsonReadOptions,
    type JsonWriteOptions,
    type Message,
    type MessageShape,
    type MutableRegistry,
    type Registry,
    toBinary,
    toJson,
} from '@bufbuild/protobuf';
import type { Path } from '@bufbuild/protobuf/reflect';
import { FileDescriptorProtoSchema, FileDescriptorSetSchema } from '@bufbuild/protobuf/wkt';
import { createValidator, type ValidationResult, type Validator, type ValidatorOptions } from '@bufbuild/protovalidate';
import { type FieldTransform, PROTOBUF_TYPE, ProtobufDeserializer, ProtobufSerializer, type RuleContext, type SchemaInfo, transform } from '@confluentinc/schemaregistry';
import { Array, Match, Predicate, Schema, String, UndefinedOr } from 'effect';
import { SchemaFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type Registration = Pick<SchemaInfo, 'references' | 'metadata' | 'ruleSet'>;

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

    static readonly info = ({ proto }: DescFile, registration: Registration = {}) => ({ ...registration, schemaType: PROTOBUF_TYPE, schema: toBinary(FileDescriptorProtoSchema, proto).toBase64() });

    readonly #descriptor: Desc;
    readonly #registry: MutableRegistry;

    constructor(descriptor: Desc, { validator, registry: extraRegistry, ...registration }: Registration & { readonly validator?: Validator | ValidatorOptions; readonly registry?: Registry } = {}) {
        const registry = createMutableRegistry(...new Set(filesOf(descriptor.file)), ...Array.fromNullishOr(extraRegistry));
        const messageSchema = Schema.declare((value): value is MessageShape<Desc> => isMessage(value, descriptor), { identifier: descriptor.typeName });
        super({
            message: UndefinedOr.match(validator, {
                onUndefined: () => messageSchema,
                onDefined: (validatorInput) => {
                    const checker = 'validate' in validatorInput ? validatorInput : createValidator({ ...validatorInput, registry: joinRegistries(registry, validatorInput.registry) });
                    return messageSchema.check(Schema.makeFilter((value) => violations(checker.validate(descriptor, value))));
                },
            }),
            info: ProtobufSchemaFormat.info(descriptor.file, registration),
            Serializer: class extends ProtobufSerializer {
                override fieldTransform(context: RuleContext, fieldTransform: FieldTransform, message: MessageShape<Desc>): Promise<unknown> {
                    return super.fieldTransform(context, fieldTransform, clone(descriptor, message));
                }
            },
            Deserializer: class extends ProtobufDeserializer {
                override protoRegistry() {
                    return registry;
                }

                override toMessageDescFromIndexes(...request: Parameters<ProtobufDeserializer['toMessageDescFromIndexes']>) {
                    const writerDescriptor = super.toMessageDescFromIndexes(...request);
                    return registry.getMessage(writerDescriptor.typeName) ?? writerDescriptor;
                }

                override fieldTransform(context: RuleContext, fieldTransform: FieldTransform, message: Message): Promise<unknown> {
                    return this.toFileDesc(this.client, context.target).then((file): unknown => transform(context, this.toMessageDescFromName(file, message.$typeName), message, fieldTransform, registry.getMessage(message.$typeName)));
                }
            },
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
                decode: SchemaFormat.attempt((value: Schema.MutableJson) => fromJson(this.#descriptor, value, { ...read, registry: joinRegistries(this.#registry, read?.registry) })),
                encode: SchemaFormat.attempt((value: MessageShape<Desc>): Schema.MutableJson => toJson(this.#descriptor, value, { ...write, registry: joinRegistries(this.#registry, write?.registry) })),
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const joinRegistries = (registry: Registry, extra: Registry | undefined) => (extra === undefined ? registry : createRegistry(registry, extra));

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
