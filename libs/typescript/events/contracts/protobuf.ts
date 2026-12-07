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
    fromJsonString,
    isMessage,
    type JsonReadOptions,
    type JsonValue,
    type JsonWriteOptions,
    type JsonWriteStringOptions,
    type MessageShape,
    type MessageValidType,
    toBinary,
    toJson,
    toJsonString,
} from '@bufbuild/protobuf';
import type { Path } from '@bufbuild/protobuf/reflect';
import { FileDescriptorProtoSchema, FileDescriptorSetSchema } from '@bufbuild/protobuf/wkt';
import { createValidator, type Validator, type ValidatorOptions } from '@bufbuild/protovalidate';
import { PROTOBUF_TYPE, ProtobufDeserializer, ProtobufSerializer } from '@confluentinc/schemaregistry';
import { Array, Boolean, Effect, Match, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, String } from 'effect';
import { Base64 } from 'effect/encoding';
import { ContractError } from '#/error';
import type { SchemaRegistry } from '#/registry';
import { ConfluentSerde } from '#/serde';
import type { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

type RegistryInput = Parameters<typeof createMutableRegistry>[number];

interface ProtobufValidationOptions {
    readonly validate?: boolean | undefined;
    readonly validator?: Validator | undefined;
    readonly validatorOptions?: ValidatorOptions | undefined;
    readonly registryInputs?: readonly RegistryInput[] | undefined;
}

type ProtobufCodecOptions = ProtobufValidationOptions & ConfluentSerde['codecOptions'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectDescFiles = (pending: readonly DescFile[], visited: ReadonlySet<DescFile>, collected: readonly DescFile[]): readonly DescFile[] =>
    Array.matchLeft(pending, {
        onEmpty: () => collected,
        onNonEmpty: (head, tail) =>
            Boolean.match(visited.has(head), {
                onTrue: () => collectDescFiles(tail, visited, collected),
                onFalse: () => collectDescFiles([...head.dependencies, ...tail], visited.union(new Set([head])), [...collected, head]),
            }),
    });

const buildRegistry = (descMessage: DescMessage, inputs?: readonly RegistryInput[], extra?: RegistryInput) => createMutableRegistry(...collectDescFiles([descMessage.file], new Set(), []), descMessage, ...(inputs ?? []), ...(extra === undefined ? [] : [extra]));

const mergeJsonRegistry = (baseRegistry: ReturnType<typeof createMutableRegistry>, extra?: JsonReadOptions['registry']) => (extra === undefined ? baseRegistry : createMutableRegistry(baseRegistry, extra));

const resolveValidator = (descMessage: DescMessage, options: ProtobufValidationOptions = {}): Validator | undefined =>
    Option.fromUndefinedOr(options.validator).pipe(
        Option.orElse(() =>
            Boolean.match(options.validate === true, {
                onFalse: Option.none<Validator>,
                onTrue: () =>
                    Option.some(
                        createValidator({
                            ...options.validatorOptions,
                            registry: buildRegistry(descMessage, options.registryInputs, options.validatorOptions?.registry),
                        }),
                    ),
            }),
        ),
        Option.getOrUndefined,
    );

const pathSegmentToKeys = Match.type<Path[number]>().pipe(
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
            valid: ({ message: validMessage }) => Effect.succeed(validMessage),
            invalid: ({ error, violations }) => {
                const ruleIds = new Set(violations.map((violation) => violation.ruleId).filter(String.isNonEmpty));
                const [singleRule] = ruleIds;
                const ruleName = ruleIds.size === 1 ? singleRule : undefined;
                const detail = Array.isReadonlyArrayNonEmpty(violations) ? violations.map((violation) => violation.toString()).join('; ') : error.message;
                return ContractError.of({ _tag: 'RuleViolation', ...(ruleName === undefined ? {} : { ruleName }), detail }, subject)(error);
            },
            error: ({ error }) => ContractError.of({ _tag: 'Configuration', detail: error.message }, subject)(error),
        }),
    );

const isJsonPrimitive = (candidate: Schema.Json): candidate is null | boolean | number | string => candidate === null || !Predicate.isObject(candidate);

const toMutableJsonCollection = (nonPrimitive: Exclude<Schema.Json, null | boolean | number | string>): JsonValue => (Array.isArray<Schema.Json>(nonPrimitive) ? nonPrimitive.map(toMutableJsonValue) : Record.map(nonPrimitive, toMutableJsonValue));

const toMutableJsonValue = (value: Schema.Json): JsonValue => (isJsonPrimitive(value) ? value : toMutableJsonCollection(value));

const tryGetter = <A, B>(run: (input: A) => B, fallback: string) =>
    SchemaGetter.transformEffect<B, A>((input, parseOptions) =>
        Effect.try({
            try: () => run(input),
            catch: (cause) => new SchemaIssue.InvalidValue({ message: Error.isError(cause) ? cause.message : fallback }, input, parseOptions),
        }),
    );

const toSchemaInfo = (descriptor: DescMessage | DescFile, options?: ConfluentSerde['registerOptions']): ConfluentSerde['schemaInfo'] => {
    const file = descriptor.kind === 'file' ? descriptor : descriptor.file;
    return ConfluentSerde.buildSchemaInfo(Base64.encode(toBinary(FileDescriptorProtoSchema, file.proto)), PROTOBUF_TYPE, options);
};

const register = (subject: string, descriptor: DescMessage | DescFile, options?: ConfluentSerde['registerOptions']): Effect.Effect<ConfluentSerde['schemaMetadata'], ContractError, SchemaRegistry> => ConfluentSerde.register(subject, () => toSchemaInfo(descriptor, options), options?.normalize);

const validate = Effect.fnUntraced(function* <Desc extends DescMessage>(descMessage: Desc, value: MessageShape<Desc>, options: Omit<ProtobufValidationOptions, 'validate'> = {}) {
    const validator =
        options.validator ??
        (yield* Effect.try({
            try: () => createValidator({ ...options.validatorOptions, registry: buildRegistry(descMessage, options.registryInputs, options.validatorOptions?.registry) }),
            catch: ContractError.configuration(descMessage.typeName, 'failed to initialize protovalidate validator'),
        }));
    return yield* validateWith(validator, descMessage, value, descMessage.typeName);
});

const message = <Desc extends DescMessage>(descMessage: Desc, options?: ProtobufValidationOptions): Schema.Codec<MessageShape<Desc>, MessageShape<Desc>> => {
    const base = Schema.declare<MessageShape<Desc>>((u): u is MessageShape<Desc> => isMessage(u, descMessage), { identifier: descMessage.typeName });
    return Option.match(Option.fromUndefinedOr(resolveValidator(descMessage, options)), {
        onNone: () => base,
        onSome: (validator) =>
            base.check(
                Schema.makeFilter((value) =>
                    Match.value(validator.validate(descMessage, value)).pipe(
                        Match.discriminatorsExhaustive('kind')({
                            valid: () => undefined,
                            invalid: ({ error, violations }) =>
                                Array.isReadonlyArrayNonEmpty(violations)
                                    ? violations.map((violation): Schema.FilterIssue => {
                                          const path = violation.field.flatMap(pathSegmentToKeys);
                                          const detail = String.isNonEmpty(violation.ruleId) ? `${violation.message} [${violation.ruleId}]` : violation.message;
                                          return Array.isReadonlyArrayNonEmpty(path) ? { path, issue: detail } : detail;
                                      })
                                    : error.message,
                            error: ({ error }) => error.message,
                        }),
                    ),
                ),
            ),
    });
};

const schema = <Desc extends DescMessage>(
    descMessage: Desc,
    options?: ProtobufValidationOptions & {
        readonly binaryReadOptions?: Partial<BinaryReadOptions> | undefined;
        readonly binaryWriteOptions?: Partial<BinaryWriteOptions> | undefined;
    },
): Schema.Codec<MessageShape<Desc>, Uint8Array> =>
    Schema.Uint8Array.pipe(
        Schema.decodeTo(message(descMessage, options), {
            decode: tryGetter((bytes) => fromBinary(descMessage, bytes, options?.binaryReadOptions), `failed to decode protobuf ${descMessage.typeName}`),
            encode: tryGetter((value) => toBinary(descMessage, value, options?.binaryWriteOptions), `failed to encode protobuf ${descMessage.typeName}`),
        }),
    );

const json = <Desc extends DescMessage>(
    descMessage: Desc,
    options?: ProtobufValidationOptions & {
        readonly jsonReadOptions?: Partial<JsonReadOptions> | undefined;
        readonly jsonWriteOptions?: Partial<JsonWriteOptions> | undefined;
    },
): Schema.Codec<MessageShape<Desc>, Schema.Json> => {
    const baseRegistry = buildRegistry(descMessage, options?.registryInputs);
    const readOptions: Partial<JsonReadOptions> = { ...options?.jsonReadOptions, registry: mergeJsonRegistry(baseRegistry, options?.jsonReadOptions?.registry) };
    const writeOptions: Partial<JsonWriteOptions> = { ...options?.jsonWriteOptions, registry: mergeJsonRegistry(baseRegistry, options?.jsonWriteOptions?.registry) };
    return Schema.Json.pipe(
        Schema.decodeTo(message(descMessage, options), {
            decode: tryGetter((raw) => fromJson(descMessage, toMutableJsonValue(raw), readOptions), `failed to decode protobuf JSON ${descMessage.typeName}`),
            encode: tryGetter((value): Schema.Json => toJson(descMessage, value, writeOptions), `failed to encode protobuf JSON ${descMessage.typeName}`),
        }),
    );
};

const jsonString = <Desc extends DescMessage>(
    descMessage: Desc,
    options?: ProtobufValidationOptions & {
        readonly jsonReadOptions?: Partial<JsonReadOptions> | undefined;
        readonly jsonWriteOptions?: Partial<JsonWriteStringOptions> | undefined;
    },
): Schema.Codec<MessageShape<Desc>, string> => {
    const baseRegistry = buildRegistry(descMessage, options?.registryInputs);
    const readOptions: Partial<JsonReadOptions> = { ...options?.jsonReadOptions, registry: mergeJsonRegistry(baseRegistry, options?.jsonReadOptions?.registry) };
    const writeOptions: Partial<JsonWriteStringOptions> = { ...options?.jsonWriteOptions, registry: mergeJsonRegistry(baseRegistry, options?.jsonWriteOptions?.registry) };
    return Schema.String.pipe(
        Schema.decodeTo(message(descMessage, options), {
            decode: tryGetter((raw) => fromJsonString(descMessage, raw, readOptions), `failed to decode protobuf JSON string ${descMessage.typeName}`),
            encode: tryGetter((value) => toJsonString(descMessage, value, writeOptions), `failed to encode protobuf JSON string ${descMessage.typeName}`),
        }),
    );
};

const fileRegistry: Schema.Codec<FileRegistry, Uint8Array> = Schema.Uint8Array.pipe(
    Schema.decodeTo(
        Schema.declare<FileRegistry>((value): value is FileRegistry => Predicate.isObject(value) && Predicate.hasProperty(value, 'kind') && value.kind === 'registry' && Predicate.hasProperty(value, 'files') && Predicate.hasProperty(value, 'getFile') && Predicate.isFunction(value.getFile), {
            identifier: 'FileRegistry',
        }),
        {
            decode: tryGetter((bytes) => createFileRegistry(fromBinary(FileDescriptorSetSchema, bytes)), 'failed to decode FileDescriptorSet'),
            encode: tryGetter(
                (registry) =>
                    toBinary(
                        FileDescriptorSetSchema,
                        create(FileDescriptorSetSchema, {
                            file: Iterator.from(registry.files)
                                .map((file) => file.proto)
                                .toArray(),
                        }),
                    ),
                'failed to encode FileDescriptorSet',
            ),
        },
    ),
);

const codec = Effect.fnUntraced(function* <Desc extends DescMessage>(descMessage: Desc, options: ProtobufCodecOptions = {}): Effect.fn.Return<WireFormat<MessageShape<Desc>, ContractError>, ContractError, SchemaRegistry> {
    const validator = yield* Effect.try({
        try: () => resolveValidator(descMessage, options),
        catch: ContractError.configuration(descMessage.typeName, 'failed to initialize protovalidate validator'),
    });
    const protoRegistry = buildRegistry(descMessage, options.registryInputs);
    return yield* ConfluentSerde.codec<MessageShape<Desc>>({
        subject: descMessage.typeName,
        options,
        recordName: descMessage.typeName,
        createSerializer: ({ client, serdeType, config, ruleRegistry }) => new ProtobufSerializer(client, serdeType, { ...config, registry: protoRegistry }, ruleRegistry),
        createDeserializer: ({ client, serdeType, config, ruleRegistry }) => new ProtobufDeserializer(client, serdeType, config, ruleRegistry),
        prepareEncode: validator === undefined ? undefined : (subject, value) => validateWith(validator, descMessage, value, subject),
        finishDecode: (subject, raw) =>
            Boolean.match(isMessage(raw, descMessage), {
                onFalse: () => ContractError.of({ _tag: 'Serialization', detail: `expected protobuf message ${descMessage.typeName}` }, subject)(),
                onTrue: () => {
                    const typed = isMessage(raw, descMessage) ? raw : undefined;
                    return Option.match(Option.fromUndefinedOr(typed), {
                        onNone: () => ContractError.of({ _tag: 'Serialization', detail: `expected protobuf message ${descMessage.typeName}` }, subject)(),
                        onSome: (validMessage) => (validator === undefined ? Effect.succeed(validMessage) : Effect.as(validateWith(validator, descMessage, validMessage, subject), validMessage)),
                    });
                },
            }),
    });
});

const ProtobufContract = {
    validate,
    message,
    schema,
    json,
    jsonString,
    fileRegistry,
    toSchemaInfo,
    register,
    codec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProtobufContract };
