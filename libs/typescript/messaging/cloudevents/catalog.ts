import { Data, Effect, type JsonSchema, Option, Record, Result, Schema, type SchemaAST, UndefinedOr } from 'effect';
import type { SecureRandom } from 'effect/crypto';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';
import type { Extension } from '#/extension';

// --- [TYPES] ---------------------------------------------------------------------------

interface Definition {
    readonly data?: Schema.ConstraintCodec<unknown, unknown, never, never>;
    readonly extensions?: Extension;
    readonly source?: string;
    readonly datacontenttype?: string;
    readonly dataschema?: string;
}

type Payload<D extends Definition> = D extends { readonly data: infer S extends Schema.Top } ? S['Type'] : unknown;
type Decoded<D extends Definition> = D extends Definition ? { readonly event: CloudEvent<Payload<D>>; readonly data: Payload<D>; readonly extensions: D extends { readonly extensions: Extension<infer S> } ? S['Type'] : CloudEvent['extensions'] } : never;
type Input = Omit<Parameters<typeof CloudEvent.of>[0], 'id' | 'source' | 'data' | 'extensions'> & { readonly id?: string | undefined; readonly source?: string | undefined; readonly data?: unknown; readonly extensions?: unknown };
type CatalogInput<D extends Record.ReadonlyRecord<string, Definition>> = Omit<Input, 'type' | 'data' | 'extensions'> &
    {
        readonly [K in keyof D & string]: { readonly type: K; readonly extensions?: Decoded<D[K]>['extensions'] | undefined } & (undefined extends Payload<D[K]> ? { readonly data?: Payload<D[K]> } : Pick<Decoded<D[K]>, 'data'>);
    }[keyof D & string];

// --- [MODELS] --------------------------------------------------------------------------

const decodeExtensions = Schema.decodeUnknownResult(CloudEvent.fields.extensions);
const malformedData = CloudEventError.from({ _tag: 'Malformed' }, 'data');
const unknownType = (type: string) => CloudEventError.from({ _tag: 'UnknownEventType' }, type);

class EventCatalog<const Definitions extends Record.ReadonlyRecord<string, Definition>> extends Data.Class<{ readonly definitions: Definitions }> {
    // --- [LOOKUP]

    readonly #codecs = Record.map(this.definitions, ({ data = Schema.Unknown, extensions, ...defaults }: Definition) => ({ defaults, extensions, schema: data, construct: Schema.decodeUnknownResult(Schema.toType(data)), decode: Schema.decodeUnknownResult(data), encode: Schema.encodeUnknownResult(data) }));

    #codec(type: string) {
        return Result.fromOption(Record.get(this.#codecs, type), unknownType(type));
    }

    #fields(input: Input) {
        return Result.gen(this, function* () {
            const { construct, extensions, defaults } = yield* this.#codec(input.type);
            const source = yield* Result.fromOption(Option.fromUndefinedOr(input.source ?? defaults.source), CloudEventError.from({ _tag: 'Malformed' }, 'source'));
            return {
                ...defaults,
                ...input,
                source,
                data: Option.fromUndefinedOr(yield* Result.mapError(construct(input.data), malformedData)),
                extensions: yield* UndefinedOr.match(extensions, { onUndefined: () => Result.mapError(decodeExtensions(input.extensions ?? {}), CloudEventError.from({ _tag: 'Malformed' }, 'extensions')), onDefined: (extension) => extension.encode(input.extensions ?? {}) }),
            };
        });
    }

    // --- [CONSTRUCTORS]

    make<const Event extends CatalogInput<Definitions> & { readonly id: string }>(input: Event): Result.Result<CloudEvent<Payload<Definitions[Event['type']]>>, CloudEventError>;
    make(input: Input & { readonly id: string }): Result.Result<CloudEvent, CloudEventError> {
        return Result.flatMap(this.#fields(input), (fields) => CloudEvent.of({ ...fields, id: input.id }));
    }

    create<const Event extends CatalogInput<Definitions>>(input: Event): Effect.Effect<CloudEvent<Payload<Definitions[Event['type']]>>, CloudEventError, SecureRandom.SecureRandom>;
    create(input: Input): Effect.Effect<CloudEvent, CloudEventError, SecureRandom.SecureRandom> {
        return this.#fields(input).pipe(Effect.fromResult, Effect.flatMap(CloudEvent.create));
    }

    // --- [CODECS]

    decode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<Decoded<Definitions[keyof Definitions]>, CloudEventError>;
    decode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<{ readonly event: CloudEvent; readonly data: unknown; readonly extensions: unknown }, CloudEventError> {
        return Result.gen(this, function* () {
            const { decode, extensions } = yield* this.#codec(event.type);
            const data = yield* Result.mapError(decode(Option.getOrUndefined(event.data), options), malformedData);
            return { event: yield* event.with({ data: Option.fromUndefinedOr(data) }), data, extensions: yield* extensions?.read(event) ?? Result.succeed(event.extensions) };
        });
    }

    encode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<CloudEvent, CloudEventError> {
        return Result.gen(this, function* () {
            const { encode, extensions } = yield* this.#codec(event.type);
            const value = yield* Result.mapError(encode(Option.getOrUndefined(event.data), options), malformedData);
            const encoded = yield* event.with({ data: Option.fromUndefinedOr(value) });
            return yield* extensions?.read(encoded).pipe(Result.flatMap((values) => extensions.write(values)(encoded))) ?? Result.succeed(encoded);
        });
    }

    is(event: CloudEvent): event is CloudEvent<Payload<Definitions[keyof Definitions]>> {
        return Option.exists(Record.get(this.#codecs, event.type), ({ construct, extensions }) => Result.isSuccess(construct(Option.getOrUndefined(event.data))) && (extensions === undefined || Result.isSuccess(extensions.read(event))));
    }

    // --- [DISPATCH]

    handle<Handlers extends { readonly [K in keyof Definitions & string]: (decoded: Decoded<Definitions[K]>) => Effect.Effect<unknown, unknown, unknown> }>(
        handlers: Handlers & Record<Exclude<keyof Handlers, keyof Definitions>, never>,
        options?: SchemaAST.ParseOptions,
    ): (event: CloudEvent) => Effect.Effect<Effect.Success<ReturnType<Handlers[keyof Definitions & string]>>, Effect.Error<ReturnType<Handlers[keyof Definitions & string]>> | CloudEventError, Effect.Services<ReturnType<Handlers[keyof Definitions & string]>>>;
    handle<A, E, R>(handlers: Record.ReadonlyRecord<string, (decoded: unknown) => Effect.Effect<A, E, R>>, options?: SchemaAST.ParseOptions): (event: CloudEvent) => Effect.Effect<A, E | CloudEventError, R> {
        return (event) =>
            this.decode(event, options).pipe(
                Effect.fromResult,
                Effect.flatMap((decoded) => Effect.fromOption(Record.get(handlers, event.type), unknownType(event.type)).pipe(Effect.flatMap((handle) => handle(decoded)))),
            );
    }

    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<keyof Definitions & string, JsonSchema.Document<'draft-2020-12'>>;
    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<string, JsonSchema.Document<'draft-2020-12'>> {
        return Record.map(this.#codecs, ({ schema }) => Schema.toJsonSchemaDocument(schema, options));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventCatalog };
