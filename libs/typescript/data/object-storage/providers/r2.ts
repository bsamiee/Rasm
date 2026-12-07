import { Array, ByteSize, Config, DateTime, Effect, Match, Option, Predicate, Record, Stream } from 'effect';
import { r2Store } from 'partial-content/r2';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface R2Config {
    readonly bucket: R2Bucket;
    readonly name: string;
    readonly signing?: Effect.Success<typeof ObjectStorage.awsEnvConfig>;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_KEYS = 1000;
const ERROR_CODE = /\((?<code>\d+)\)$/u;
const REASONS: Record.ReadonlyRecord<string, StorageError['reason']> = {
    '10007': { _tag: 'NotFound' },
    '10020': { _tag: 'InvalidKey' },
    '10024': { _tag: 'NotFound' },
    '10031': { _tag: 'PreconditionFailed' },
    '10039': { _tag: 'Unsupported', detail: 'range is unsatisfiable' },
    '10058': { _tag: 'Throttled', retryAfter: Option.none() },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const toError =
    (operation: StorageError['operation'], key?: string) =>
    (cause: unknown): StorageError => {
        const numeric = Error.isError(cause) && Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? `${cause.code}` : undefined;
        const code = numeric ?? (Error.isError(cause) ? ERROR_CODE.exec(cause.message)?.groups?.['code'] : undefined);
        return StorageError.of({ reason: (code === undefined ? undefined : REASONS[code]) ?? { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
    };
const unquoteEtag = (etag: string): string => (etag.startsWith('"') && etag.endsWith('"') && etag.length >= 2 ? etag.slice(1, -1) : etag);
const toObjectInfo = (object: R2Object) => {
    const { sha256 } = object.checksums;
    const size = Match.value(object.range).pipe(
        Match.when({ length: Match.number }, ({ length }) => length),
        Match.when({ offset: Match.number }, ({ offset }) => Math.max(0, object.size - offset)),
        Match.orElse(() => object.size),
    );
    const lastModified = Option.getOrUndefined(DateTime.make(object.uploaded));
    return {
        key: object.key,
        size: ByteSize.bytes(size),
        ...(object.httpMetadata?.contentType === undefined ? {} : { contentType: object.httpMetadata.contentType }),
        etag: object.httpEtag,
        ...(lastModified === undefined ? {} : { lastModified }),
        ...(object.httpMetadata?.contentEncoding === undefined ? {} : { contentEncoding: object.httpMetadata.contentEncoding }),
        ...(sha256 === undefined ? {} : { digest: new Uint8Array(sha256).toBase64() }),
        ...(object.customMetadata === undefined || Record.isEmptyRecord(object.customMetadata) ? {} : { metadata: object.customMetadata }),
    };
};
const hasBody = (object: R2Object | R2ObjectBody): object is R2ObjectBody => 'body' in object;
const makeBackend = ({ bucket, name, signing }: R2Config): Backend => {
    const get: Backend['get'] = Effect.fnUntraced(function* (key, options = {}) {
        const result = yield* Effect.tryPromise<R2Object | R2ObjectBody | null, StorageError>({
            try: () =>
                bucket.get(key, {
                    ...(options.range === undefined ? {} : { range: options.range.end === undefined ? { offset: options.range.start } : { offset: options.range.start, length: options.range.end - options.range.start + 1 } }),
                    ...(options.ifMatch === undefined ? {} : { onlyIf: { etagMatches: unquoteEtag(options.ifMatch) } }),
                }),
            catch: toError('get', key),
        });
        const found = yield* Option.fromNullOr(result).pipe(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key })));
        const withBody = yield* Option.liftPredicate(found, hasBody).pipe(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key })));
        yield* Option.fromUndefinedOr(options.range).pipe(
            Option.match({
                onNone: () => Effect.void,
                onSome: (range) => ObjectStorage.clampRange(key, range, ByteSize.bytes(withBody.size)).pipe(Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => withBody.body.cancel(), catch: toError('get', key) })))),
            }),
        );
        return ObjectStorage.read(toObjectInfo(withBody), Stream.fromReadableStream<Uint8Array, StorageError>({ evaluate: () => withBody.body, onError: toError('get', key) }));
    });
    const put: Backend['put'] = Effect.fnUntraced(function* (key, body, options = {}) {
        const bytes = yield* ObjectStorage.toBytes(body);
        const httpMetadata: R2HTTPMetadata = {
            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
            ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
        };
        const onlyIf: R2Conditional = {
            ...(options.ifNoneMatch === undefined ? {} : { etagDoesNotMatch: options.ifNoneMatch }),
            ...(options.ifMatch === undefined ? {} : { etagMatches: unquoteEtag(options.ifMatch) }),
        };
        const hasHttpMetadata = options.contentType !== undefined || options.contentEncoding !== undefined || options.cacheControl !== undefined;
        const hasOnlyIf = options.ifNoneMatch !== undefined || options.ifMatch !== undefined;
        const stored = yield* Effect.tryPromise<R2Object | null, StorageError>({
            try: () =>
                bucket.put(key, bytes, {
                    ...(hasHttpMetadata ? { httpMetadata } : {}),
                    ...(options.metadata === undefined ? {} : { customMetadata: { ...options.metadata } }),
                    ...(hasOnlyIf ? { onlyIf } : {}),
                }),
            catch: toError('put', key),
        });
        return stored === null ? yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key }) : toObjectInfo(stored);
    });
    return {
        objects: r2Store({ bucket, reservedPrefix: '' }),
        ...(signing === undefined ? {} : ObjectStorage.sigV4(name, signing)),
        head: (key) => Effect.tryPromise({ try: () => bucket.head(key), catch: toError('head', key) }).pipe(Effect.map((found) => Option.map(Option.fromNullOr(found), toObjectInfo))),
        get,
        put,
        delete: (key) => Effect.tryPromise({ try: () => bucket.delete(key), catch: toError('delete', key) }),
        deleteMany: (keys) => Effect.forEach(Array.chunksOf(keys, MAX_KEYS), (chunk) => Effect.tryPromise({ try: () => bucket.delete([...chunk]), catch: toError('delete') }), { discard: true }),
        copy: Effect.fnUntraced(
            function* (sourceKey, destinationKey, options = {}) {
                const source = yield* get(sourceKey);
                const contentType = options.contentType ?? source.info.contentType;
                const metadata = options.metadata ?? source.info.metadata;
                return yield* put(destinationKey, source.stream, {
                    ...(contentType === undefined ? {} : { contentType }),
                    ...(source.info.contentEncoding === undefined ? {} : { contentEncoding: source.info.contentEncoding }),
                    ...(options.ifNoneMatch === undefined ? {} : { ifNoneMatch: options.ifNoneMatch }),
                    ...(metadata === undefined ? {} : { metadata }),
                });
            },
            Effect.mapError(({ reason, key, cause }) => StorageError.of({ reason, operation: 'copy', key: Option.getOrUndefined(key), cause })),
        ),
        list: ({ prefix, delimiter, limit } = {}) => {
            const pageLimit = limit === undefined ? undefined : Math.min(limit, MAX_KEYS);
            return Stream.paginate(
                undefined,
                Effect.fnUntraced(function* (cursor: string | undefined) {
                    const page = yield* Effect.tryPromise({
                        try: () =>
                            bucket.list({
                                include: ['httpMetadata', 'customMetadata'],
                                ...(prefix === undefined ? {} : { prefix }),
                                ...(delimiter === undefined ? {} : { delimiter }),
                                ...(pageLimit === undefined ? {} : { limit: pageLimit }),
                                ...(cursor === undefined ? {} : { cursor }),
                            }),
                        catch: toError('list', prefix),
                    });
                    const objects = page.objects.map((object) => ({ _tag: 'Object' as const, info: toObjectInfo(object) }));
                    const prefixes = page.delimitedPrefixes.map((entry) => ({ _tag: 'Prefix' as const, prefix: entry }));
                    return [[...objects, ...prefixes], page.truncated ? Option.some(page.cursor) : Option.none()] as const;
                }),
            );
        },
        abortUpload: (key, uploadId) => Effect.tryPromise({ try: () => bucket.resumeMultipartUpload(key, uploadId).abort(), catch: toError('abort', key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => Effect.void)),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const R2 = {
    layer: (config: R2Config) => ObjectStorage.layer(Effect.sync(() => makeBackend(config))),
    layerConfig: (config: Config.Wrap<R2Config>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.map(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
