import { Buffer } from 'node:buffer';
import {
    type Client as ConfluentClient,
    type DeserializerConfig as ConfluentDeserializerConfig,
    DualSchemaIdDeserializer,
    HeaderSchemaIdSerializer,
    PrefixSchemaIdDeserializer,
    PrefixSchemaIdSerializer,
    type RuleRegistry,
    type SchemaInfo as ConfluentSchemaInfo,
    SerdeType,
    type SerializerConfig as ConfluentSerializerConfig,
    SubjectNameStrategyType,
    ValidationRulesExecution,
} from '@confluentinc/schemaregistry';
import { Cache, Duration, Effect, Exit, Match, Option, Record, Redacted, Result, String } from 'effect';
import { ContractError } from '#/error';
import { SchemaRegistry } from '#/registry';
import { RuleExecutors } from '#/rules';
import type { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

type RegistrySchemaInfo = Parameters<SchemaRegistry['Service']['register']>[1];
type RegistrySchemaMetadata = Effect.Success<ReturnType<SchemaRegistry['Service']['registerFullResponse']>>;
type WireHeaders = typeof WireFormat.Headers.Type;

interface SerdeRegisterOptions {
    readonly references?: RegistrySchemaInfo['references'];
    readonly metadata?: RegistrySchemaInfo['metadata'];
    readonly ruleSet?: RegistrySchemaInfo['ruleSet'];
    readonly normalize?: boolean | undefined;
}

interface SerdeCodecOptions {
    readonly kind?: typeof WireFormat.Kind.Type | undefined;
    readonly subjectNameStrategy?: typeof SchemaRegistry.SubjectNameStrategy.Type | undefined;
    readonly subjectNameStrategyConfig?: Readonly<Record<string, string>> | undefined;
    readonly schemaIdPlacement?: 'prefix' | 'header' | undefined;
    readonly deserializerSchemaIdPlacement?: 'dual' | 'prefix' | undefined;
    readonly autoRegister?: boolean | undefined;
    readonly useSchemaId?: number | undefined;
    readonly useLatestVersion?: boolean | undefined;
    readonly useLatestWithMetadata?: Readonly<Record<string, string>> | undefined;
    readonly normalize?: boolean | undefined;
    readonly ruleConfig?: Readonly<Record<string, string | Redacted.Redacted<string>>> | undefined;
    readonly validationRulesExecution?: typeof SchemaRegistry.ValidationRulesExecution.Type | undefined;
    readonly validationRulesFailFast?: boolean | undefined;
    readonly cacheCapacity?: number | undefined;
    readonly cacheLatestTtl?: Duration.Input | undefined;
}

interface ConfluentSerde {
    readonly schemaInfo: RegistrySchemaInfo;
    readonly schemaMetadata: RegistrySchemaMetadata;
    readonly registerOptions: SerdeRegisterOptions;
    readonly codecOptions: SerdeCodecOptions;
}

interface RawSerializer {
    readonly serialize: (topic: string, msg: unknown, headers?: Record<string, Buffer>) => Promise<Buffer>;
    readonly subjectName: (topic: string, info?: ConfluentSchemaInfo) => Promise<string>;
}

interface RawDeserializer {
    readonly deserialize: (topic: string, payload: Buffer, headers?: Record<string, Buffer>) => Promise<unknown>;
}

interface SerializerEnv {
    readonly client: ConfluentClient;
    readonly serdeType: SerdeType;
    readonly config: ConfluentSerializerConfig;
    readonly ruleRegistry: RuleRegistry | undefined;
}

interface DeserializerEnv {
    readonly client: ConfluentClient;
    readonly serdeType: SerdeType;
    readonly config: ConfluentDeserializerConfig;
    readonly ruleRegistry: RuleRegistry | undefined;
}

interface CodecSpec<A, R = never> {
    readonly subject: string;
    readonly options: SerdeCodecOptions;
    readonly recordName?: string | undefined;
    readonly explicitSchema?: RegistrySchemaInfo | undefined;
    readonly createSerializer: (env: SerializerEnv) => RawSerializer;
    readonly createDeserializer: (env: DeserializerEnv) => RawDeserializer;
    readonly prepareEncode?: ((subject: string, value: A) => Effect.Effect<unknown, ContractError, R>) | undefined;
    readonly finishDecode: (subject: string, raw: unknown) => Effect.Effect<A, ContractError, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const utf8Encoder = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const toBuffer = (bytes: Uint8Array): Buffer => (Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength));

const fromBuffer = (bytes: Uint8Array): Uint8Array => (Buffer.isBuffer(bytes) ? new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength) : bytes);

const toHeaderValue = (entry: unknown): Result.Result<Uint8Array, void> => {
    if (entry instanceof Uint8Array) {
        return Result.succeed(fromBuffer(entry));
    }
    if (typeof entry === 'string') {
        return Result.succeed(utf8Encoder.encode(entry));
    }
    return Result.failVoid;
};

const toConfluentHeaders = (headers: WireHeaders | undefined, allocateEmpty: boolean): Record<string, Buffer> | undefined => {
    if (headers !== undefined) {
        return Record.map(headers, toBuffer);
    }
    return allocateEmpty ? {} : undefined;
};

const fromConfluentHeaders = (headers: Record<string, Buffer>): WireHeaders => Record.filterMap(headers, toHeaderValue);

const buildSchemaInfo = (schema: string, schemaType: string, options?: SerdeRegisterOptions): RegistrySchemaInfo => ({
    schema,
    schemaType,
    ...(options?.references === undefined ? {} : { references: options.references }),
    ...(options?.metadata === undefined ? {} : { metadata: options.metadata }),
    ...(options?.ruleSet === undefined ? {} : { ruleSet: options.ruleSet }),
});

const register = (subject: string, computeInfo: () => RegistrySchemaInfo, normalize?: boolean): Effect.Effect<RegistrySchemaMetadata, ContractError, SchemaRegistry> =>
    Effect.gen(function* () {
        const registry = yield* SchemaRegistry;
        const info = yield* Effect.try({
            try: computeInfo,
            catch: ContractError.fromForeign(subject),
        });
        return yield* registry.registerFullResponse(subject, info, normalize ?? false);
    });

const codec = Effect.fnUntraced(function* <A, R = never>(spec: CodecSpec<A, R>): Effect.fn.Return<WireFormat<A, ContractError, R>, ContractError, SchemaRegistry> {
    const { subject: codecSubject, options, recordName, explicitSchema, createSerializer, createDeserializer, prepareEncode, finishDecode } = spec;
    const registry = yield* SchemaRegistry;
    const client = yield* Effect.fromOption(SchemaRegistry.clientOf(registry), () => ContractError.configuration(codecSubject, 'SchemaRegistry service has no underlying Confluent client')());
    const executors = yield* Effect.serviceOption(RuleExecutors);
    const ruleRegistry = executors.pipe(Option.flatMap(RuleExecutors.registryOf), Option.getOrUndefined);
    const optionRuleConfig = options.ruleConfig === undefined ? {} : Record.map(options.ruleConfig, (value) => (Redacted.isRedacted(value) ? Redacted.value(value) : value));
    const mergedRuleConfig: Readonly<Record<string, string>> = {
        ...Option.match(executors, { onNone: () => ({}), onSome: (service) => service.ruleConfig }),
        ...optionRuleConfig,
    };
    const serdeType = options.kind === 'key' ? SerdeType.KEY : SerdeType.VALUE;
    const isHeaderPlacement = options.schemaIdPlacement === 'header';
    const strategy = options.subjectNameStrategy ?? 'TOPIC';
    const subjectStrategy = (strategy === 'RECORD' || strategy === 'TOPIC_RECORD') && recordName !== undefined && String.isNonEmpty(recordName) ? { subjectNameStrategy: (topic: string) => (strategy === 'RECORD' ? recordName : `${topic}-${recordName}`) } : { subjectNameStrategyType: SubjectNameStrategyType[strategy] };
    const latestWithMetadata = options.useLatestWithMetadata !== undefined && !Record.isEmptyReadonlyRecord(options.useLatestWithMetadata) ? { ...options.useLatestWithMetadata } : undefined;
    const baseSerdeConfig = {
        ...subjectStrategy,
        ...(options.subjectNameStrategyConfig === undefined ? {} : { subjectNameStrategyConfig: { ...options.subjectNameStrategyConfig } }),
        ...(options.cacheCapacity === undefined ? {} : { cacheCapacity: options.cacheCapacity }),
        ...(options.cacheLatestTtl === undefined ? {} : { cacheLatestTtlSecs: Duration.toSeconds(options.cacheLatestTtl) }),
        ...(Record.isEmptyReadonlyRecord(mergedRuleConfig) ? {} : { ruleConfig: { ...mergedRuleConfig } }),
    };
    const hasExplicitLookup = options.useSchemaId !== undefined || options.useLatestVersion === true || latestWithMetadata !== undefined;
    const makeSerializerConfig = (overrideSchemaId?: number): ConfluentSerializerConfig => {
        const explicitSchemaId = overrideSchemaId ?? options.useSchemaId;
        const autoRegisterSchemas = explicitSchema === undefined ? options.autoRegister : false;
        const shouldDefaultLatest = explicitSchemaId === undefined && !hasExplicitLookup && options.autoRegister !== true && options.useLatestVersion !== false;
        const useLatestVersion = shouldDefaultLatest ? true : options.useLatestVersion;
        return {
            ...baseSerdeConfig,
            schemaIdSerializer: isHeaderPlacement ? HeaderSchemaIdSerializer : PrefixSchemaIdSerializer,
            ...(autoRegisterSchemas === undefined ? {} : { autoRegisterSchemas }),
            ...(explicitSchemaId === undefined ? {} : { useSchemaId: explicitSchemaId }),
            ...(latestWithMetadata === undefined ? {} : { useLatestWithMetadata: latestWithMetadata }),
            ...(useLatestVersion === undefined ? {} : { useLatestVersion }),
            ...(options.normalize === undefined ? {} : { normalizeSchemas: options.normalize }),
            ...(options.validationRulesExecution === undefined ? {} : { validationRulesExecution: ValidationRulesExecution[options.validationRulesExecution] }),
            ...(options.validationRulesFailFast === undefined ? {} : { validationRulesFailFast: options.validationRulesFailFast }),
        };
    };
    const deserializerConfig: ConfluentDeserializerConfig = {
        ...baseSerdeConfig,
        schemaIdDeserializer: options.deserializerSchemaIdPlacement === 'prefix' ? PrefixSchemaIdDeserializer : DualSchemaIdDeserializer,
        ...(options.useLatestVersion === undefined ? {} : { useLatestVersion: options.useLatestVersion }),
        ...(latestWithMetadata === undefined ? {} : { useLatestWithMetadata: latestWithMetadata }),
    };
    const { baseSerializer, deserializer } = yield* Effect.try({
        try: () => ({
            baseSerializer: createSerializer({ client, serdeType, config: makeSerializerConfig(), ruleRegistry }),
            deserializer: createDeserializer({ client, serdeType, config: deserializerConfig, ruleRegistry }),
        }),
        catch: ContractError.configuration(codecSubject, 'failed to initialize codec'),
    });
    const explicitMode = Match.value({
        hasExplicit: explicitSchema !== undefined,
        hasExplicitLookup,
        autoRegister: options.autoRegister,
        useLatestVersion: options.useLatestVersion,
    }).pipe(
        Match.when({ hasExplicit: true, hasExplicitLookup: false, autoRegister: true }, () => 'register' as const),
        Match.when({ hasExplicit: true, hasExplicitLookup: false, useLatestVersion: false }, () => 'lookup' as const),
        Match.option,
    );
    const subjectSchemaInfo: ConfluentSchemaInfo | undefined =
        explicitSchema === undefined
            ? undefined
            : {
                  schema: explicitSchema.schema,
                  ...(explicitSchema.schemaType === undefined ? {} : { schemaType: explicitSchema.schemaType }),
                  ...(explicitSchema.references === undefined ? {} : { references: explicitSchema.references.map(({ name, subject, version }) => ({ name, subject, version })) }),
              };
    const serializerCache =
        Option.isNone(explicitMode) || explicitSchema === undefined
            ? undefined
            : yield* Cache.makeWith(
                  Effect.fnUntraced(function* (topic: string) {
                      const resolvedSubject = yield* Effect.tryPromise({
                          try: () => baseSerializer.subjectName(topic, subjectSchemaInfo),
                          catch: ContractError.fromForeign(topic),
                      });
                      const normalize = options.normalize ?? false;
                      const schemaId = yield* explicitMode.value === 'register' ? registry.register(resolvedSubject, explicitSchema, normalize) : registry.getId(resolvedSubject, explicitSchema, normalize);
                      return yield* Effect.try({
                          try: () => createSerializer({ client, serdeType, config: makeSerializerConfig(schemaId), ruleRegistry }),
                          catch: ContractError.configuration(resolvedSubject, 'failed to initialize serializer'),
                      });
                  }),
                  {
                      capacity: options.cacheCapacity ?? 1000,
                      timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
                  },
              );

    const encode: WireFormat<A, ContractError, R>['encode'] = Effect.fnUntraced(function* (subject, value, headers) {
        const prepared: unknown = prepareEncode === undefined ? value : yield* prepareEncode(subject, value);
        const serializer = serializerCache === undefined ? baseSerializer : yield* Cache.get(serializerCache, subject);
        const mutableHeaders = toConfluentHeaders(headers, isHeaderPlacement);
        const payloadBuffer = yield* Effect.tryPromise({
            try: () => serializer.serialize(subject, prepared, mutableHeaders),
            catch: ContractError.fromForeign(subject),
        });
        const payload = fromBuffer(payloadBuffer);
        if (mutableHeaders === undefined) {
            return { payload };
        }
        const outHeaders = fromConfluentHeaders(mutableHeaders);
        return Record.isEmptyReadonlyRecord(outHeaders) ? { payload } : { payload, headers: outHeaders };
    });

    const decode: WireFormat<A, ContractError, R>['decode'] = Effect.fnUntraced(function* (subject, payload, headers) {
        if (payload.byteLength === 0) {
            return yield* ContractError.of({ _tag: 'WireFormat', detail: 'empty payload' }, subject)();
        }
        const raw: unknown = yield* Effect.tryPromise({
            try: () => deserializer.deserialize(subject, toBuffer(payload), toConfluentHeaders(headers, false)),
            catch: ContractError.fromForeign(subject),
        });
        return yield* finishDecode(subject, raw);
    });

    return { encode, decode };
});

const ConfluentSerde = {
    toBuffer,
    fromBuffer,
    buildSchemaInfo,
    register,
    codec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfluentSerde };
