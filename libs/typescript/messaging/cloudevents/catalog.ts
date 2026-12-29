import { Data, Effect, flow, type JsonSchema, Option, Record, Result, Schema, type SchemaAST } from 'effect';
import type { SecureRandom } from 'effect/crypto';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';
import type { Extension } from '#/extension';

// --- [TYPES] ---------------------------------------------------------------------------

interface Definition {
    readonly data?: Schema.ConstraintCodec<unknown, unknown, never, never>;
    readonly extensions?: Pick<Extension, 'schema'>;
    readonly source?: string;
    readonly datacontenttype?: string;
    readonly dataschema?: string;
}
type Payload<D extends Definition> = D extends { readonly data: infer S extends Schema.Top } ? S['Type'] : unknown;
type Decoded<D extends Definition> = D extends Definition ? { readonly event: CloudEvent<Payload<D>>; readonly data: Payload<D>; readonly extensions: D extends Required<Pick<Definition, 'extensions'>> ? D['extensions']['schema']['Type'] : CloudEvent['extensions'] } : never;
type Input = Omit<Parameters<typeof CloudEvent.create>[0], 'source' | 'data' | 'extensions'> & { readonly source?: string | undefined; readonly data?: unknown; readonly extensions?: unknown };
type CatalogInput<D extends Record.ReadonlyRecord<string, Definition>> = Omit<Input, 'type' | 'data' | 'extensions'> &
    {
        readonly [K in keyof D & string]: { readonly type: K; readonly extensions?: Decoded<D[K]>['extensions'] | undefined } & (undefined extends Payload<D[K]> ? { readonly data?: Payload<D[K]> } : Pick<Decoded<D[K]>, 'data'>);
    }[keyof D & string];

class EventCatalog<const Definitions extends Record.ReadonlyRecord<string, Definition>> extends Data.Class<{ readonly definitions: Definitions }> {
    readonly #codecs = Record.map(this.definitions, ({ data = Schema.Unknown, extensions, ...defaults }: Definition) => ({ defaults, data: codec('data', data), extensions: codec('extensions', extensions?.schema ?? CloudEvent.fields.extensions) }));

    #codec(type: string) {
        return Result.fromOption(Record.get(this.#codecs, type), unknownType(type));
    }

    #fields(input: Input) {
        return Result.gen(this, function* () {
            const { defaults, data, extensions } = yield* this.#codec(input.type);
            const source = yield* Result.fromNullishOr(input.source ?? defaults.source, CloudEventError.from({ _tag: 'Malformed' }, 'source'));
            return { ...defaults, ...input, source, data: Option.fromUndefinedOr(yield* data.make(input.data)), extensions: yield* extensions.encode(input.extensions ?? {}) };
        });
    }

    // --- [CONSTRUCTION]

    of<const Event extends CatalogInput<Definitions> & { readonly id: string }>(input: Event): Result.Result<CloudEvent<Payload<Definitions[Event['type']]>>, CloudEventError>;
    of(input: Input & { readonly id: string }): Result.Result<CloudEvent, CloudEventError> {
        return Result.flatMap(this.#fields(input), (fields) => CloudEvent.of({ ...fields, id: input.id }));
    }

    create<const Event extends CatalogInput<Definitions>>(input: Event): Effect.Effect<CloudEvent<Payload<Definitions[Event['type']]>>, CloudEventError, SecureRandom.SecureRandom>;
    create(input: Input): Effect.Effect<CloudEvent, CloudEventError, SecureRandom.SecureRandom> {
        return this.#fields(input).pipe(Effect.fromResult, Effect.flatMap(CloudEvent.create));
    }

    // --- [EVENTS]

    is(event: CloudEvent): event is CloudEvent<Payload<Definitions[keyof Definitions]>> {
        return Option.exists(Record.get(this.#codecs, event.type), ({ data, extensions }) => data.is(Option.getOrUndefined(event.data)) && Result.isSuccess(extensions.decode(event.extensions)));
    }

    decode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<Decoded<Definitions[keyof Definitions]>, CloudEventError>;
    decode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<{ readonly event: CloudEvent; readonly data: unknown; readonly extensions: unknown }, CloudEventError> {
        return Result.gen(this, function* () {
            const codecs = yield* this.#codec(event.type);
            const data = yield* codecs.data.decode(Option.getOrUndefined(event.data), options);
            return { event: yield* event.with({ data: Option.fromUndefinedOr(data) }), data, extensions: yield* codecs.extensions.decode(event.extensions, options) };
        });
    }

    encode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<CloudEvent, CloudEventError> {
        return Result.gen(this, function* () {
            const { data, extensions } = yield* this.#codec(event.type);
            const extensionAttributes = yield* Result.flatMap(extensions.decode(event.extensions, options), (values) => extensions.encode(values, options));
            return yield* event.with({ data: Option.fromUndefinedOr(yield* data.encode(Option.getOrUndefined(event.data), options)), extensions: { ...event.extensions, ...extensionAttributes } });
        });
    }

    handle<Handlers extends { readonly [K in keyof Definitions & string]: (decoded: Decoded<Definitions[K]>) => Effect.Effect<unknown, unknown, unknown> }>(
        handlers: Handlers & Record<Exclude<keyof Handlers, keyof Definitions>, never>,
        options?: SchemaAST.ParseOptions,
    ): (event: CloudEvent) => Effect.Effect<Effect.Success<ReturnType<Handlers[keyof Definitions & string]>>, Effect.Error<ReturnType<Handlers[keyof Definitions & string]>> | CloudEventError, Effect.Services<ReturnType<Handlers[keyof Definitions & string]>>>;
    handle<A, E, R>(handlers: Record.ReadonlyRecord<string, (decoded: unknown) => Effect.Effect<A, E, R>>, options?: SchemaAST.ParseOptions): (event: CloudEvent) => Effect.Effect<A, E | CloudEventError, R> {
        return Effect.fnUntraced({ self: this }, function* (event) {
            const decoded = yield* Effect.fromResult(this.decode(event, options));
            const handler = yield* Effect.fromOption(Record.get(handlers, event.type), unknownType(event.type));
            return yield* handler(decoded);
        });
    }

    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<keyof Definitions & string, JsonSchema.Document<'draft-2020-12'>>;
    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<string, JsonSchema.Document<'draft-2020-12'>> {
        return Record.map(this.definitions, ({ data = Schema.Unknown }: Definition) => Schema.toJsonSchemaDocument(data, options));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unknownType = (type: string) => CloudEventError.from({ _tag: 'UnknownEventType' }, type);

const codec = <I>(subject: string, schema: Schema.ConstraintCodec<unknown, I, never, never>) => {
    const mapSchemaError = <Arguments extends readonly unknown[], A>(run: (...input: Arguments) => Result.Result<A, unknown>) => flow(run, Result.mapError(CloudEventError.from({ _tag: 'Malformed' }, subject)));
    return { is: Schema.is(schema), make: mapSchemaError(Schema.decodeUnknownResult(Schema.toType(schema))), decode: mapSchemaError(Schema.decodeUnknownResult(schema)), encode: mapSchemaError(Schema.encodeUnknownResult(schema)) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventCatalog };
