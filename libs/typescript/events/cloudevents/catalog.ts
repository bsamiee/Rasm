import { Array, Boolean, DateTime, Effect, HashSet, type JsonSchema, Option, Record, Result, Schema, type SchemaAST } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CloudEventError } from '#/error';
import { CloudEvent } from '#/event';
import { Extensions } from '#/extensions';

// --- [TYPES] ---------------------------------------------------------------------------

type SyncSchema = Schema.ConstraintCodec<unknown, unknown, never, never>;
type SyncExtensionSpec = Parameters<typeof Extensions.read>[0];
type ExtensionOutput<Ext extends SyncExtensionSpec | undefined> = Ext extends SyncExtensionSpec ? Ext['Type'] : CloudEvent['extensions'];

interface DefineOptions<Type extends string, DataSchema extends SyncSchema, ExtSchema extends SyncExtensionSpec | undefined> {
    readonly type: Type;
    readonly data?: DataSchema | undefined;
    readonly extensions?: ExtSchema | undefined;
    readonly datacontenttype?: string | undefined;
    readonly dataschema?: string | undefined;
    readonly source?: string | undefined;
}

interface DecodedEvent<Type extends string, Data, Ext> extends Pick<CloudEvent, 'id' | 'source' | 'specversion' | 'datacontenttype' | 'dataschema' | 'subject' | 'time'> {
    readonly type: Type;
    readonly data: Data;
    readonly extensions: Ext;
    readonly envelope: CloudEvent<Data>;
}

type DefinitionInput<Data, Ext extends SyncExtensionSpec | undefined, Id> = Id &
    (undefined extends Data ? { readonly data?: Data | undefined } : { readonly data: Data }) & {
        readonly source?: string | undefined;
        readonly datacontenttype?: string | undefined;
        readonly dataschema?: string | undefined;
        readonly subject?: string | undefined;
        readonly time?: DateTime.Utc | undefined;
        readonly extensions?: ExtensionOutput<Ext> | undefined;
    };

interface AnyEventDefinition {
    readonly type: string;
    readonly schema: SyncSchema;
    readonly extensionsSchema: SyncExtensionSpec | undefined;
    readonly datacontenttype: string | undefined;
    readonly dataschema: string | undefined;
    readonly source: string | undefined;
    decode(envelope: CloudEvent, options?: SchemaAST.ParseOptions): Effect.Effect<DecodedEvent<string, unknown, unknown>, CloudEventError>;
    encode(event: CloudEvent, options?: SchemaAST.ParseOptions): Effect.Effect<CloudEvent, CloudEventError>;
    is(envelope: CloudEvent): boolean;
    jsonSchema(options?: Schema.ToJsonSchemaOptions): JsonSchema.Document<'draft-2020-12'>;
}

interface EventDefinition<Type extends string, DataSchema extends SyncSchema, ExtSchema extends SyncExtensionSpec | undefined> extends AnyEventDefinition {
    readonly type: Type;
    readonly schema: DataSchema;
    readonly extensionsSchema: ExtSchema;
    make(input: DefinitionInput<DataSchema['Type'], ExtSchema, { readonly id: string }>): Result.Result<CloudEvent<DataSchema['Type']>, CloudEventError>;
    create(input: DefinitionInput<DataSchema['Type'], ExtSchema, { readonly id?: string | undefined }>): Effect.Effect<CloudEvent<DataSchema['Type']>, CloudEventError, SecureRandom.SecureRandom>;
    decode(envelope: CloudEvent, options?: SchemaAST.ParseOptions): Effect.Effect<DecodedEvent<Type, DataSchema['Type'], ExtensionOutput<ExtSchema>>, CloudEventError>;
    encode(event: CloudEvent<DataSchema['Type']>, options?: SchemaAST.ParseOptions): Effect.Effect<CloudEvent, CloudEventError>;
    is(envelope: CloudEvent): envelope is CloudEvent<DataSchema['Type']>;
}

type DecodedOf<D extends AnyEventDefinition> = Effect.Success<ReturnType<D['decode']>>;
type HandlerMap<Defs extends readonly AnyEventDefinition[]> = {
    readonly [D in Defs[number] as D['type']]: (event: DecodedOf<D>) => Effect.Effect<unknown, unknown, unknown>;
};
type HandlerEffect<Handlers, Keys extends PropertyKey> = {
    [K in Keys & keyof Handlers]: Handlers[K] extends (...args: never) => infer Out ? Out : never;
}[Keys & keyof Handlers];

// --- [MODELS] --------------------------------------------------------------------------

class EventCatalog<const Defs extends readonly AnyEventDefinition[]> {
    // --- [CONSTRUCTORS]

    static readonly #decodeRawExtensions = Schema.decodeUnknownResult(Schema.Record(Schema.String, CloudEvent.CeAttributeValue));
    static readonly #toDataError = (error: Schema.SchemaError) => CloudEventError.invalidEnvelope('data', error.message)(error);
    static readonly #toExtensionsError = (error: Schema.SchemaError) => CloudEventError.invalidAttribute('extensions', error.message)(error);

    static define<const Type extends string, DataSchema extends SyncSchema = Schema.Unknown, ExtSchema extends SyncExtensionSpec | undefined = undefined>(options: DefineOptions<Type, DataSchema, ExtSchema>): EventDefinition<Type, DataSchema, ExtSchema>;
    static define(options: DefineOptions<string, SyncSchema, SyncExtensionSpec | undefined>): EventDefinition<string, SyncSchema, SyncExtensionSpec | undefined> {
        const dataSchema: SyncSchema = options.data ?? Schema.Unknown;
        const decodeData = Schema.decodeUnknownResult(dataSchema);
        const encodeData = Schema.encodeUnknownResult(dataSchema);
        const validateData = Schema.decodeUnknownResult(Schema.toType(dataSchema));
        const isData = Schema.is(dataSchema);
        const extSchema = options.extensions;

        const buildEvent = (id: string, time: DateTime.Utc | undefined, input: DefinitionInput<unknown, SyncExtensionSpec | undefined, { readonly id?: string | undefined }>): Result.Result<CloudEvent, CloudEventError> =>
            Result.gen(function* () {
                const source = yield* Option.fromUndefinedOr(input.source ?? options.source).pipe(Result.fromOption(CloudEventError.invalidAttribute('source', 'source is required when event definition has no default source')));
                const data = yield* Result.mapError(validateData(input.data), EventCatalog.#toDataError);
                const rawExtensions = input.extensions !== undefined && extSchema === undefined ? yield* Result.mapError(EventCatalog.#decodeRawExtensions(input.extensions), EventCatalog.#toExtensionsError) : undefined;
                const event = yield* CloudEvent.make({
                    id,
                    source,
                    type: options.type,
                    datacontenttype: input.datacontenttype ?? options.datacontenttype,
                    dataschema: input.dataschema ?? options.dataschema,
                    subject: input.subject,
                    time,
                    ...(rawExtensions === undefined ? {} : { extensions: rawExtensions }),
                    ...(data === undefined ? {} : { data }),
                });
                return extSchema !== undefined && input.extensions !== undefined ? yield* Extensions.write(extSchema, input.extensions)(event) : event;
            });

        return {
            type: options.type,
            schema: dataSchema,
            extensionsSchema: extSchema,
            datacontenttype: options.datacontenttype,
            dataschema: options.dataschema,
            source: options.source,
            make: (input) => buildEvent(input.id, input.time, input),
            create: Effect.fnUntraced(function* (input) {
                const id = input.id ?? (yield* SecureRandom.SecureRandom.use((random) => random.uuidV7()));
                const time = input.time ?? (yield* DateTime.now);
                return yield* Effect.fromResult(buildEvent(id, time, input));
            }),
            decode: Effect.fnUntraced(function* (envelope, parseOptions) {
                yield* Boolean.match(envelope.type === options.type, {
                    onTrue: () => Effect.void,
                    onFalse: () => CloudEventError.invalidAttribute('type', `expected ${options.type}, received ${envelope.type}`)(),
                });
                const decodedData = yield* decodeData(envelope.data, parseOptions).pipe(Result.mapError(EventCatalog.#toDataError), Effect.fromResult);
                const decodedExtensions = extSchema === undefined ? envelope.extensions : yield* Effect.fromResult(Extensions.read(extSchema, envelope, parseOptions));
                const typedEnvelope = decodedData === undefined ? envelope.withoutData() : yield* Effect.fromResult(envelope.withData(decodedData));
                return {
                    type: options.type,
                    id: envelope.id,
                    source: envelope.source,
                    specversion: envelope.specversion,
                    datacontenttype: envelope.datacontenttype,
                    dataschema: envelope.dataschema,
                    subject: envelope.subject,
                    time: envelope.time,
                    data: decodedData,
                    extensions: decodedExtensions,
                    envelope: typedEnvelope,
                };
            }),
            encode: Effect.fnUntraced(function* (event, parseOptions) {
                yield* Boolean.match(event.type === options.type, {
                    onTrue: () => Effect.void,
                    onFalse: () => CloudEventError.invalidAttribute('type', `expected ${options.type}, received ${event.type}`)(),
                });
                const encodedData = event.hasData ? yield* encodeData(event.data, parseOptions).pipe(Result.mapError(EventCatalog.#toDataError), Effect.fromResult) : undefined;
                const withEncodedData = event.hasData ? yield* Effect.fromResult(event.withData(encodedData)) : event;
                return yield* Option.match(Option.fromUndefinedOr(extSchema), {
                    onNone: () => Effect.succeed(withEncodedData),
                    onSome: (schema) =>
                        Extensions.read(schema, withEncodedData, parseOptions).pipe(
                            Result.flatMap((parsedExt) => Extensions.write(schema, parsedExt, parseOptions)(withEncodedData)),
                            Effect.fromResult,
                        ),
                });
            }),
            is: (envelope): envelope is CloudEvent => envelope.type === options.type && isData(envelope.data) && (extSchema === undefined || Result.isSuccess(Extensions.read(extSchema, envelope))),
            jsonSchema: (jsonOptions) => Schema.toJsonSchemaDocument(dataSchema, jsonOptions),
        };
    }

    static readonly make = <const CatalogDefs extends readonly AnyEventDefinition[]>(definitions: CatalogDefs): EventCatalog<CatalogDefs> => {
        const duplicate = Array.mapAccum(definitions, HashSet.empty<string>(), (seen, definition) => (HashSet.has(seen, definition.type) ? ([seen, Option.some(definition.type)] as const) : ([HashSet.add(seen, definition.type), Option.none<string>()] as const)))[1].find(Option.isSome);
        return Option.match(Option.fromUndefinedOr(duplicate), {
            onSome: (duplicated) => {
                throw CloudEventError.invalidEnvelope('catalog', `duplicate event type ${duplicated.value}`)();
            },
            onNone: () => new EventCatalog(definitions, new Map(definitions.map((definition) => [definition.type, definition] as const))),
        });
    };

    // --- [INSTANCE]

    readonly definitions: Defs;
    readonly #byType: ReadonlyMap<string, AnyEventDefinition>;
    readonly types: ReadonlySet<Defs[number]['type']>;

    private constructor(definitions: Defs, byType: ReadonlyMap<string, AnyEventDefinition>) {
        this.definitions = definitions;
        this.#byType = byType;
        this.types = new Set(definitions.map((definition) => definition.type));
    }

    get<Type extends Defs[number]['type']>(type: Type): Option.Option<Extract<Defs[number], { readonly type: Type }>>;
    get(type: string): Option.Option<Defs[number]>;
    get(type: string): Option.Option<AnyEventDefinition> {
        return Option.fromUndefinedOr(this.#byType.get(type));
    }

    decode(envelope: CloudEvent, options?: SchemaAST.ParseOptions): Effect.Effect<DecodedOf<Defs[number]>, CloudEventError>;
    decode(envelope: CloudEvent, options?: SchemaAST.ParseOptions): Effect.Effect<DecodedEvent<string, unknown, unknown>, CloudEventError> {
        return Option.match(Option.fromUndefinedOr(this.#byType.get(envelope.type)), {
            onNone: () => CloudEventError.unknownEventType(envelope.type)(),
            onSome: (definition) => definition.decode(envelope, options),
        });
    }

    handle<Handlers extends HandlerMap<Defs>>(
        handlers: Handlers & Record<Exclude<keyof Handlers, Defs[number]['type']>, never>,
        options?: SchemaAST.ParseOptions,
    ): (envelope: CloudEvent) => Effect.Effect<Effect.Success<HandlerEffect<Handlers, Defs[number]['type']>>, Effect.Error<HandlerEffect<Handlers, Defs[number]['type']>> | CloudEventError, Effect.Services<HandlerEffect<Handlers, Defs[number]['type']>>>;
    handle<A, E, R>(handlers: Record.ReadonlyRecord<string, { handle(event: DecodedEvent<string, unknown, unknown>): Effect.Effect<A, E, R> }['handle']>, options?: SchemaAST.ParseOptions): (envelope: CloudEvent) => Effect.Effect<A, E | CloudEventError, R> {
        const byType = this.#byType;
        return Effect.fnUntraced(function* (envelope: CloudEvent) {
            const definition = yield* Effect.fromOption(Option.fromUndefinedOr(byType.get(envelope.type)), CloudEventError.unknownEventType(envelope.type));
            const handler = yield* Effect.fromOption(Record.get(handlers, definition.type), CloudEventError.unknownEventType(definition.type));
            return yield* handler(yield* definition.decode(envelope, options));
        });
    }

    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<Defs[number]['type'], JsonSchema.Document<'draft-2020-12'>>;
    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<string, JsonSchema.Document<'draft-2020-12'>> {
        return Record.fromIterableWith(this.definitions, (definition) => [definition.type, definition.jsonSchema(options)]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventCatalog };
