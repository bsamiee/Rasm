import { Buffer } from 'node:buffer';
import * as Confluent from '@confluentinc/schemaregistry';
import { Cache, Duration, Effect, Exit, Match, Option, Predicate, Record, Redacted, Result, String } from 'effect';
import { ContractError } from '#/error';
import { SchemaRegistry } from '#/registry';
import { RuleExecutors } from '#/rules';
import type { WireFormat } from '#/wire';

// --- [TYPES] ---------------------------------------------------------------------------

type WireHeaders = Record.ReadonlyRecord<string, Uint8Array>;
type WireKind = 'key' | 'value';

interface SerdeRegisterOptions extends Pick<Confluent.SchemaInfo, 'references' | 'metadata' | 'ruleSet'> {
    readonly normalize?: boolean | undefined;
}

interface SerdeCodecOptions {
    readonly kind?: WireKind | undefined;
    readonly subjectNameStrategy?: Confluent.SubjectNameStrategyType | undefined;
    readonly subjectNameStrategyConfig?: Record.ReadonlyRecord<string, string> | undefined;
    readonly schemaIdPlacement?: 'prefix' | 'header' | undefined;
    readonly deserializerSchemaIdPlacement?: 'dual' | 'prefix' | undefined;
    readonly autoRegister?: boolean | undefined;
    readonly useSchemaId?: number | undefined;
    readonly useLatestVersion?: boolean | undefined;
    readonly useLatestWithMetadata?: Record.ReadonlyRecord<string, string> | undefined;
    readonly normalize?: boolean | undefined;
    readonly ruleConfig?: Record.ReadonlyRecord<string, string | Redacted.Redacted<string>> | undefined;
    readonly validationRulesExecution?: Confluent.ValidationRulesExecution | undefined;
    readonly validationRulesFailFast?: boolean | undefined;
    readonly cacheCapacity?: number | undefined;
    readonly cacheLatestTtl?: Duration.Input | undefined;
}

interface ConfluentSerde {
    readonly schemaInfo: Confluent.SchemaInfo;
    readonly schemaMetadata: Confluent.SchemaMetadata;
    readonly registerOptions: SerdeRegisterOptions;
    readonly codecOptions: SerdeCodecOptions;
}

interface RawSerializer {
    readonly serialize: (topic: string, msg: unknown, headers?: Record<string, Buffer>) => Promise<Buffer>;
    readonly subjectName: (topic: string, info?: Confluent.SchemaInfo) => Promise<string>;
}

interface RawDeserializer {
    readonly deserialize: (topic: string, payload: Buffer, headers?: Record<string, Buffer>) => Promise<unknown>;
}

interface SerdeEnv<C> {
    readonly client: Confluent.Client;
    readonly serdeType: Confluent.SerdeType;
    readonly config: C;
    readonly ruleRegistry: Confluent.RuleRegistry | undefined;
}

interface CodecSpec<A, R = never> {
    readonly subject: string;
    readonly options: SerdeCodecOptions;
    readonly recordName?: string | undefined;
    readonly explicitSchema?: Confluent.SchemaInfo | undefined;
    readonly createSerializer: (env: SerdeEnv<Confluent.SerializerConfig>) => RawSerializer;
    readonly createDeserializer: (env: SerdeEnv<Confluent.DeserializerConfig>) => RawDeserializer;
    readonly prepareEncode?: ((subject: string, value: A) => Effect.Effect<unknown, ContractError, R>) | undefined;
    readonly finishDecode: (subject: string, raw: unknown) => Effect.Effect<A, ContractError, R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const utf8Encoder = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const toBuffer = (bytes: Uint8Array): Buffer => (Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength));

const fromBuffer = (bytes: Uint8Array): Uint8Array => (Buffer.isBuffer(bytes) ? new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength) : bytes);

const toHeaderValue = (entry: unknown): Result.Result<Uint8Array, void> =>
    Match.value(entry).pipe(
        Match.when(Predicate.isUint8Array, (bytes) => Result.succeed(fromBuffer(bytes))),
        Match.when(Predicate.isString, (text) => Result.succeed(utf8Encoder.encode(text))),
        Match.orElse(() => Result.failVoid),
    );

const toConfluentHeaders = (headers: WireHeaders | undefined, allocateEmpty: boolean): Record<string, Buffer> | undefined =>
    Option.match(Option.fromUndefinedOr(headers), {
        onSome: (present) => Record.map(present, toBuffer),
        onNone: () => (allocateEmpty ? {} : undefined),
    });

const fromConfluentHeaders = (headers: Record.ReadonlyRecord<string, Buffer>): WireHeaders => Record.filterMap(headers, toHeaderValue);

const buildSchemaInfo = (schema: string, schemaType: string, options?: SerdeRegisterOptions): Confluent.SchemaInfo => ({
    schema,
    schemaType,
    ...(options?.references === undefined ? {} : { references: options.references }),
    ...(options?.metadata === undefined ? {} : { metadata: options.metadata }),
    ...(options?.ruleSet === undefined ? {} : { ruleSet: options.ruleSet }),
});

const register = (subject: string, computeInfo: () => Confluent.SchemaInfo, normalize?: boolean): Effect.Effect<Confluent.SchemaMetadata, ContractError, SchemaRegistry> =>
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
    const mergedRuleConfig: Record.ReadonlyRecord<string, string> = {
        ...Option.match(executors, { onNone: () => ({}), onSome: (service) => service.ruleConfig }),
        ...optionRuleConfig,
    };
    const serdeType = options.kind === 'key' ? Confluent.SerdeType.KEY : Confluent.SerdeType.VALUE;
    const isHeaderPlacement = options.schemaIdPlacement === 'header';
    const strategy = options.subjectNameStrategy ?? Confluent.SubjectNameStrategyType.TOPIC;
    const subjectStrategy =
        (strategy === Confluent.SubjectNameStrategyType.RECORD || strategy === Confluent.SubjectNameStrategyType.TOPIC_RECORD) && recordName !== undefined && String.isNonEmpty(recordName)
            ? { subjectNameStrategy: (topic: string) => (strategy === Confluent.SubjectNameStrategyType.RECORD ? recordName : `${topic}-${recordName}`) }
            : { subjectNameStrategyType: strategy };
    const latestWithMetadata = options.useLatestWithMetadata !== undefined && !Record.isEmptyReadonlyRecord(options.useLatestWithMetadata) ? { ...options.useLatestWithMetadata } : undefined;
    const baseSerdeConfig = {
        ...subjectStrategy,
        ...(options.subjectNameStrategyConfig === undefined ? {} : { subjectNameStrategyConfig: { ...options.subjectNameStrategyConfig } }),
        ...(options.cacheCapacity === undefined ? {} : { cacheCapacity: options.cacheCapacity }),
        ...(options.cacheLatestTtl === undefined ? {} : { cacheLatestTtlSecs: Duration.toSeconds(options.cacheLatestTtl) }),
        ...(Record.isEmptyReadonlyRecord(mergedRuleConfig) ? {} : { ruleConfig: { ...mergedRuleConfig } }),
    };
    const hasExplicitLookup = options.useSchemaId !== undefined || options.useLatestVersion === true || latestWithMetadata !== undefined;
    const makeSerializerConfig = (overrideSchemaId?: number): Confluent.SerializerConfig => {
        const explicitSchemaId = overrideSchemaId ?? options.useSchemaId;
        const autoRegisterSchemas = explicitSchema === undefined ? options.autoRegister : false;
        const shouldDefaultLatest = explicitSchemaId === undefined && !hasExplicitLookup && options.autoRegister !== true && options.useLatestVersion !== false;
        const useLatestVersion = shouldDefaultLatest ? true : options.useLatestVersion;
        return {
            ...baseSerdeConfig,
            schemaIdSerializer: isHeaderPlacement ? Confluent.HeaderSchemaIdSerializer : Confluent.PrefixSchemaIdSerializer,
            ...(autoRegisterSchemas === undefined ? {} : { autoRegisterSchemas }),
            ...(explicitSchemaId === undefined ? {} : { useSchemaId: explicitSchemaId }),
            ...(latestWithMetadata === undefined ? {} : { useLatestWithMetadata: latestWithMetadata }),
            ...(useLatestVersion === undefined ? {} : { useLatestVersion }),
            ...(options.normalize === undefined ? {} : { normalizeSchemas: options.normalize }),
            ...(options.validationRulesExecution === undefined ? {} : { validationRulesExecution: options.validationRulesExecution }),
            ...(options.validationRulesFailFast === undefined ? {} : { validationRulesFailFast: options.validationRulesFailFast }),
        };
    };
    const deserializerConfig: Confluent.DeserializerConfig = {
        ...baseSerdeConfig,
        schemaIdDeserializer: options.deserializerSchemaIdPlacement === 'prefix' ? Confluent.PrefixSchemaIdDeserializer : Confluent.DualSchemaIdDeserializer,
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
    const serializerCache = yield* Option.zipWith(explicitMode, Option.fromUndefinedOr(explicitSchema), (mode, schemaInfo) => ({ mode, schemaInfo })).pipe(
        Option.match({
            onNone: () => Effect.undefined,
            onSome: ({ mode, schemaInfo }) =>
                Cache.makeWith(
                    Effect.fnUntraced(function* (topic: string) {
                        const resolvedSubject = yield* Effect.tryPromise({
                            try: () => baseSerializer.subjectName(topic, schemaInfo),
                            catch: ContractError.fromForeign(topic),
                        });
                        const normalize = options.normalize ?? false;
                        const schemaId = yield* mode === 'register' ? registry.register(resolvedSubject, schemaInfo, normalize) : registry.getId(resolvedSubject, schemaInfo, normalize);
                        return yield* Effect.try({
                            try: () => createSerializer({ client, serdeType, config: makeSerializerConfig(schemaId), ruleRegistry }),
                            catch: ContractError.configuration(resolvedSubject, 'failed to initialize serializer'),
                        });
                    }),
                    {
                        capacity: options.cacheCapacity ?? 1000,
                        timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero),
                    },
                ),
        }),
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
        return Option.match(Option.fromUndefinedOr(mutableHeaders), {
            onNone: () => ({ payload }),
            onSome: (writtenHeaders) => {
                const outHeaders = fromConfluentHeaders(writtenHeaders);
                return Record.isEmptyReadonlyRecord(outHeaders) ? { payload } : { payload, headers: outHeaders };
            },
        });
    });

    const decode: WireFormat<A, ContractError, R>['decode'] = Effect.fnUntraced(function* (subject, payload, headers) {
        yield* payload.byteLength === 0 ? ContractError.of({ _tag: 'WireFormat', detail: 'empty payload' }, subject)() : Effect.void;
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
