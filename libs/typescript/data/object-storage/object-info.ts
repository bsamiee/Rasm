import { Effect, Option, Predicate, Record, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import type { Provider } from '#/provider';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = Effect.Error<ReturnType<Provider['head']>>;

const omitUndefined = <S extends Schema.Top>(schema: S) =>
    schema.pipe(Schema.optional, Schema.decodeTo(schema.pipe(Schema.toType, Schema.optionalKey), { decode: SchemaGetter.transformOptional((value: Option.Option<S['Type'] | undefined>) => Option.filter(value, Predicate.isNotUndefined)), encode: SchemaGetter.passthroughSubtype<S['Type'] | undefined, S['Type']>() }));

const Attributes = Schema.Struct({ ...Struct.Record(['contentType', 'contentEncoding', 'contentLanguage', 'contentDisposition', 'cacheControl'], omitUndefined(Schema.String)), metadata: omitUndefined(Schema.Record(Schema.String, Schema.String)) });

class ObjectInfo extends Schema.Opaque<ObjectInfo>()(Attributes.pipe(Schema.fieldsAssign({ key: Schema.String, size: Schema.ByteSizeFromNumber, ...Struct.Record(['etag', 'digest'], omitUndefined(Schema.String)), lastModified: omitUndefined(Schema.Union([Schema.DateTimeUtcFromDate, Schema.DateTimeUtcFromString])) }))) {
    static readonly Attributes = Attributes;

    static readonly headers = ({ metadata = {}, ...attributes }: typeof Attributes.Type, prefix: { readonly attribute: string; readonly metadata: string }): Record<string, string> => ({
        ...Record.mapKeys<string, string, string>(attributes, (name) => `${prefix.attribute}${String.kebabCase(name)}`),
        ...Record.mapKeys(metadata, (name) => `${prefix.metadata}${name}`),
    });

    static readonly responseHeaders = (attributes: typeof Attributes.Type) => ObjectInfo.headers(Struct.omit(attributes, ['metadata']), { attribute: 'response-', metadata: '' });

    static readonly checkPreconditions = <R>(info: Effect.Effect<Pick<typeof ObjectInfo.Encoded, 'etag'>, Failure, R>, { ifMatch, ifNoneMatch }: { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: '*' | undefined }): Effect.Effect<void, Failure, R> =>
        info.pipe(
            Effect.asSome,
            Effect.catchTag('NotFound', () => Effect.succeedNone),
            Effect.filterOrFail(
                (current) => (ifNoneMatch === undefined || Option.isNone(current)) && (ifMatch === undefined || Option.exists(current, ({ etag }) => ifMatch === '*' || etag === ifMatch)),
                () => ({ _tag: 'PreconditionFailed' as const }),
            ),
            Effect.asVoid,
        );

    static readonly resolveRange = (info: Pick<typeof ObjectInfo.Encoded, 'etag' | 'size'>, { range, ...condition }: Parameters<Provider['get']>[1]) =>
        ObjectInfo.checkPreconditions(Effect.succeed(info), condition).pipe(
            Effect.andThen(UndefinedOr.match(range, { onUndefined: () => Effect.undefined, onDefined: ({ start, end = info.size - 1 }) => (start < info.size ? Effect.succeed({ start, end: Math.min(end, info.size - 1) }) : Effect.fail({ _tag: 'RangeNotSatisfiable' as const })) })),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectInfo };
