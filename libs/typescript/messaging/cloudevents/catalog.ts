import { Data, Effect, type JsonSchema, Option, Record, Result, Schema, type SchemaAST } from 'effect';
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

interface Decoded<D extends Definition> {
    readonly event: CloudEvent<D extends { readonly data: infer C extends Schema.Top } ? C['Type'] : unknown>;
    readonly data: D extends { readonly data: infer C extends Schema.Top } ? C['Type'] : unknown;
    readonly extensions: D extends { readonly extensions: Extension<infer S> } ? S['Type'] : CloudEvent['extensions'];
}

type Input<D extends Definition, Id = { readonly id: string }> = Omit<Parameters<typeof CloudEvent.of>[0], 'id' | 'source' | 'data' | 'extensions'> &
    Id & {
        readonly source?: string | undefined;
        readonly extensions?: Decoded<D>['extensions'] | undefined;
    } & (undefined extends Decoded<D>['data'] ? { readonly data?: Decoded<D>['data'] } : { readonly data: Decoded<D>['data'] });

// --- [MODELS] --------------------------------------------------------------------------

const decodeExtensions = Schema.decodeUnknownResult(CloudEvent.fields.extensions);

class EventCatalog<const Definitions extends Record.ReadonlyRecord<string, Definition>> extends Data.Class<{ readonly definitions: Definitions }> {
    // --- [LOOKUP]

    #definition(type: string) {
        return Result.fromOption(Record.get(this.definitions, type), CloudEventError.from({ _tag: 'UnknownEventType' }, type)).pipe(Result.map(({ data = Schema.Unknown, extensions, ...definition }) => ({ ...definition, data, extensions: Option.fromUndefinedOr(extensions) })));
    }

    #fields(input: Omit<Input<Definition, { readonly id?: string | undefined }>, 'extensions'> & { readonly extensions?: unknown }) {
        return Result.gen(this, function* () {
            const { data, extensions, ...defaults } = yield* this.#definition(input.type);
            const source = yield* Result.fromOption(Option.fromUndefinedOr(input.source ?? defaults.source), CloudEventError.from({ _tag: 'Malformed' }, 'source'));
            return {
                ...defaults,
                ...input,
                source,
                data: Option.fromUndefinedOr(yield* Result.mapError(Schema.decodeUnknownResult(Schema.toType(data))(input.data), CloudEventError.from({ _tag: 'Malformed' }, 'data'))),
                extensions: yield* Option.match(extensions, {
                    onNone: () => Result.mapError(decodeExtensions(input.extensions ?? {}), CloudEventError.from({ _tag: 'Malformed' }, 'extensions')),
                    onSome: (extension) => extension.encode(input.extensions ?? {}),
                }),
            };
        });
    }

    // --- [CONSTRUCTORS]

    make<Type extends keyof Definitions & string>(input: Input<Definitions[Type]> & { readonly type: Type }): Result.Result<CloudEvent<Decoded<Definitions[Type]>['data']>, CloudEventError>;
    make(input: Omit<Input<Definition, { readonly id?: string | undefined }>, 'extensions'> & { readonly id: string; readonly extensions?: unknown }): Result.Result<CloudEvent, CloudEventError> {
        return Result.flatMap(this.#fields(input), (fields) => CloudEvent.of({ ...fields, id: input.id }));
    }

    create<Type extends keyof Definitions & string>(input: Input<Definitions[Type], { readonly id?: string | undefined }> & { readonly type: Type }): Effect.Effect<CloudEvent<Decoded<Definitions[Type]>['data']>, CloudEventError, SecureRandom.SecureRandom>;
    create(input: Omit<Input<Definition, { readonly id?: string | undefined }>, 'extensions'> & { readonly extensions?: unknown }): Effect.Effect<CloudEvent, CloudEventError, SecureRandom.SecureRandom> {
        return this.#fields(input).pipe(Effect.fromResult, Effect.flatMap(CloudEvent.create));
    }

    // --- [CODECS]

    decode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<Decoded<Definitions[keyof Definitions]>, CloudEventError>;
    decode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<{ readonly event: CloudEvent; readonly data: unknown; readonly extensions: unknown }, CloudEventError> {
        return Result.gen(this, function* () {
            const { data, extensions } = yield* this.#definition(event.type);
            const value = yield* Result.mapError(Schema.decodeUnknownResult(data)(Option.getOrUndefined(event.data), options), CloudEventError.from({ _tag: 'Malformed' }, 'data'));
            return {
                event: yield* event.with({ data: Option.fromUndefinedOr(value) }),
                data: value,
                extensions: yield* Option.match(extensions, { onNone: () => Result.succeed(event.extensions), onSome: (extension) => extension.read(event) }),
            };
        });
    }

    encode(event: CloudEvent, options?: SchemaAST.ParseOptions): Result.Result<CloudEvent, CloudEventError> {
        return Result.gen(this, function* () {
            const { data, extensions } = yield* this.#definition(event.type);
            const value = yield* Result.mapError(Schema.encodeUnknownResult(data)(Option.getOrUndefined(event.data), options), CloudEventError.from({ _tag: 'Malformed' }, 'data'));
            const encoded = yield* event.with({ data: Option.fromUndefinedOr(value) });
            return yield* Option.match(extensions, { onNone: () => Result.succeed(encoded), onSome: (extension) => Result.flatMap(extension.read(encoded), (values) => extension.write(values)(encoded)) });
        });
    }

    is(event: CloudEvent): event is CloudEvent<Decoded<Definitions[keyof Definitions]>['data']> {
        return Result.isSuccess(
            this.#definition(event.type).pipe(
                Result.filterOrFail(({ data }) => event.data.pipe(Option.getOrUndefined, Schema.is(data)), CloudEventError.from({ _tag: 'Malformed' }, 'data')),
                Result.flatMap(({ extensions }) => Result.transposeMapOption(extensions, (extension) => extension.read(event))),
            ),
        );
    }

    // --- [DISPATCH]

    handle<Handlers extends { readonly [Type in keyof Definitions]: (decoded: Decoded<Definitions[Type]>) => Effect.Effect<unknown, unknown, unknown> }>(
        handlers: Handlers & Record<Exclude<keyof Handlers, keyof Definitions>, never>,
        options?: SchemaAST.ParseOptions,
    ): (event: CloudEvent) => Effect.Effect<Effect.Success<ReturnType<Handlers[keyof Definitions]>>, Effect.Error<ReturnType<Handlers[keyof Definitions]>> | CloudEventError, Effect.Services<ReturnType<Handlers[keyof Definitions]>>>;
    handle<A, E, R>(handlers: Record.ReadonlyRecord<string, (decoded: unknown) => Effect.Effect<A, E, R>>, options?: SchemaAST.ParseOptions): (event: CloudEvent) => Effect.Effect<A, E | CloudEventError, R> {
        return (event) =>
            Result.all([this.decode(event, options), Result.fromOption(Record.get(handlers, event.type), CloudEventError.from({ _tag: 'UnknownEventType' }, event.type))]).pipe(
                Effect.fromResult,
                Effect.flatMap(([decoded, handler]) => handler(decoded)),
            );
    }

    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<keyof Definitions & string, JsonSchema.Document<'draft-2020-12'>>;
    jsonSchemas(options?: Schema.ToJsonSchemaOptions): Record.ReadonlyRecord<string, JsonSchema.Document<'draft-2020-12'>> {
        return Record.map(this.definitions, ({ data = Schema.Unknown }) => Schema.toJsonSchemaDocument(data, options));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { EventCatalog };
