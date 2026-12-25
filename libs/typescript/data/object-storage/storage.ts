import { Array, ByteSize, Cause, Clock, type Config, Context, DateTime, Duration, Effect, ErrorReporter, Filter, Function, Layer, LogLevel, Match, Number, Option, Order, Predicate, Record, Ref, Result, Schema, type Scope, Stream, String, Struct, type Types, UndefinedOr } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { buildContentDisposition, ObjectChangedError, ObjectNotFoundError, type ObjectStore, representationCoding, StoreUnavailableError, toObjectBody } from 'partial-content';
import { encodeKeyPath } from 'partial-content/http';
import { type ServeContext, type ServeObjectOptions, serveObject } from 'partial-content/web';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import type { Provider } from '#/provider';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

type Attributes = typeof ObjectInfo.Attributes.Encoded;
type Failure = Effect.Error<ReturnType<Provider['head']>>;

interface ListOptions {
    readonly prefix?: string | undefined;
    readonly limit?: number | undefined;
    readonly pageSize?: number | undefined;
    readonly concurrency?: number | undefined;
}

const Entry = Schema.TaggedUnion({ Object: { info: Schema.toType(ObjectInfo) }, Folder: { prefix: Schema.String } });
const ByteRange = Schema.Struct({ start: Schema.Natural, end: Schema.optional(Schema.Natural) }).check(Schema.makeFilter(({ start, end = start }) => end >= start));

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: (provider: Provider) => {
        const toError =
            (operation: string, key?: string) =>
            ({ cause, key: failedKey = key, ...reason }: Failure) =>
                ObjectStorageError.of(reason, operation, cause, { key: failedKey });
        const requireSupport = <A>(capability: A | undefined, operation: string, key?: string) => Effect.fromOption(Option.fromUndefinedOr(capability), ObjectStorageError.from({ _tag: 'Unsupported' }, operation, { key }));
        const { isKey = isUrlKey } = provider;
        const checkKeys = (operation: string, keys: readonly string[], isValidKey = isKey) =>
            Option.match(
                Array.findFirst(keys, (key) => key === '' || !isValidKey(key)),
                { onNone: () => Effect.void, onSome: (key) => toError(operation, key)({ _tag: 'InvalidKey' }) },
            );
        const attempt = <A>(operation: string, key: string, run: Effect.Effect<A, Failure>) => Effect.andThen(checkKeys(operation, [key]), Effect.mapError(run, toError(operation, key)));
        const stat = (operation: string, key: string) => attempt(operation, key, Effect.flatMap(provider.head(key), decodeInfo));
        const find = (operation: string, key: string) =>
            stat(operation, key).pipe(
                Effect.asSome,
                Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.succeedNone),
            );

        const get = Effect.fn('ObjectStorage.get')(function* (key: string, { range, ifMatch }: { readonly range?: typeof ByteRange.Type | undefined; readonly ifMatch?: string | undefined } = {}) {
            const refuse = toError('get', key);
            yield* range === undefined || isByteRange(range) ? Effect.void : refuse({ _tag: 'RangeNotSatisfiable' });
            const object = yield* attempt('get', key, provider.get(key, { range, ifMatch }));
            const info = yield* Effect.mapError(decodeInfo(object.info), refuse);
            const stream = Stream.mapError(object.stream, refuse);
            return { info, range: object.range, stream, bytes: Stream.mkUint8Array(stream) };
        });

        const put = Effect.fn('ObjectStorage.put')(function* <E = never, R = never>(
            key: string,
            body: Uint8Array | string | Stream.Stream<Uint8Array, E, R>,
            {
                partSize,
                concurrency = 4,
                size,
                ifMatch,
                ifNoneMatch,
                ...options
            }: Attributes & { readonly size?: ByteSize.ByteSize | undefined; readonly partSize?: ByteSize.ByteSize | undefined; readonly concurrency?: number | undefined } & (
                    | { readonly ifNoneMatch?: '*' | undefined; readonly ifMatch?: never }
                    | { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: never }
                ) = {},
        ): Effect.fn.Return<ObjectInfo, ObjectStorageError | Types.NoInfer<E>, Types.NoInfer<R>> {
            const [context, bodyError, byteCount, attributes] = yield* Effect.all([Effect.context<R>(), Ref.make(Option.none<E>()), Ref.make(0), decodeAttributes(options)]);
            const bytes = Predicate.isString(body) ? encoder.encode(body) : body;
            const length = Stream.isStream(bytes) ? UndefinedOr.map(size, ByteSize.toNumberUnsafe) : bytes.byteLength;
            const stream = (Stream.isStream(bytes) ? bytes : Stream.make(bytes)).pipe(
                Stream.tap(({ byteLength }) => Ref.update(byteCount, Number.sum(byteLength))),
                Stream.tapError((error) => Ref.set(bodyError, Option.some(error))),
                Stream.mapError((cause) => ({ _tag: 'Unavailable' as const, cause })),
                Stream.provideContext(context),
            );
            const write = provider.put(key, stream, { attributes, size: length, partSize: PresignedUrl.partSize(length, partSize), concurrency, condition: { ...(ifMatch !== undefined && { ifMatch }), ...(ifNoneMatch !== undefined && { ifNoneMatch }) } }).pipe(
                Effect.catchTag('NotFound', (failure): Effect.Effect<never, Failure> => Effect.fail(ifMatch === undefined ? failure : { ...failure, _tag: 'PreconditionFailed' })),
                Effect.zipWith(Ref.get(byteCount), (answer, streamedSize) => ({ size: streamedSize, ...answer, key })),
                Effect.flatMap(decodeInfo),
            );
            return yield* attempt('put', key, write).pipe(Effect.catch((error) => Effect.flatMap(Ref.get(bodyError), Option.match({ onNone: (): Effect.Effect<never, E | ObjectStorageError> => error, onSome: Effect.fail }))));
        });

        const sign = Effect.fn('ObjectStorage.sign')(function* (
            target: typeof PresignedUrl.Request.Type,
            { expiresIn = Duration.minutes(15), size, overwrite = false, ...options }: Attributes & { readonly expiresIn?: Duration.Input | undefined; readonly size?: ByteSize.ByteSize | undefined; readonly overwrite?: boolean | undefined } = {},
        ) {
            yield* checkKeys('sign', [target.key], Predicate.and(isKey, isUrlKey));
            const { maxExpiry, run } = yield* requireSupport(provider.sign, 'sign', target.key);
            const lifetime = yield* Duration.fromInputUnsafe(expiresIn).pipe(Duration.max(Duration.seconds(1)), Option.liftPredicate(Predicate.and(Duration.isFinite, Duration.isLessThanOrEqualTo(maxExpiry))), Effect.fromOption(ObjectStorageError.from({ _tag: 'ExpiryOutOfRange' }, 'sign', { key: target.key })));
            const contentDisposition = PresignedUrl.Request.matchOrElse(target, { GetObject: ({ filename }) => UndefinedOr.map(filename, (name) => buildContentDisposition(name, { type: 'attachment' })) }, Function.constUndefined);
            const [signedAt, attributes] = yield* Effect.all([DateTime.now, decodeAttributes({ contentDisposition, ...options })]);
            const signed = yield* Effect.mapError(run(target, { attributes, size: UndefinedOr.map(size, ByteSize.toNumberUnsafe), overwrite, signedAt, expiresAt: DateTime.addDuration(signedAt, lifetime) }), toError('sign', target.key));
            return PresignedUrl.make({ ...signed, method: PresignedUrl.methods[target._tag] });
        });

        const listEntries = (operation: string, { prefix = '', limit = globalThis.Number.POSITIVE_INFINITY, pageSize = limit, concurrency = 16 }: ListOptions = {}, delimiter = '') => {
            const refuse = toError(operation, prefix);
            const folderOf = (key: string) => (delimiter === '' ? Option.none<string>() : Option.map(String.indexOf(delimiter, prefix.length)(key), (index) => key.slice(0, index + delimiter.length)));
            const entries: Stream.Stream<typeof Entry.Type, ObjectStorageError> =
                'entries' in provider.list
                    ? provider.list.entries(Record.filter({ prefix, delimiter }, String.isNonEmpty), Math.min(limit, pageSize, provider.list.limit)).pipe(Stream.mapEffect(toEntry), Stream.mapError(refuse))
                    : provider.list.keys(prefix).pipe(
                          Effect.mapBoth({
                              onFailure: refuse,
                              onSuccess: (keys) =>
                                  keys
                                      .filter((key) => key.startsWith(prefix))
                                      .toSorted(Order.String)
                                      .map((key) => Option.getOrElse(folderOf(key), () => key)),
                          }),
                          Effect.map(Array.dedupeAdjacent),
                          Stream.fromIterableEffect,
                          Stream.mapEffect(
                              (key): Effect.Effect<Option.Option<typeof Entry.Type>, ObjectStorageError> => (Option.isSome(folderOf(key)) ? Effect.succeedSome(Entry.cases.Folder.make({ prefix: key })) : Effect.map(find(operation, key), (object) => Option.map(object, (info) => Entry.cases.Object.make({ info })))),
                              { concurrency },
                          ),
                          Stream.filterMap(Result.fromOption(Function.constVoid)),
                      );
            return entries.pipe(Stream.take(limit), Stream.withSpan(`ObjectStorage.${operation}`));
        };

        return Effect.succeed({
            get,
            put,
            sign,
            head: Effect.fn('ObjectStorage.head')((key: string) => find('head', key)),
            list: (options?: ListOptions) => listEntries('list', options).pipe(Stream.filterMap(Filter.tagged('Object')), Stream.map(Struct.get('info'))),
            listFolder: ({ delimiter = '/', ...options }: ListOptions & { readonly delimiter?: string | undefined } = {}) => listEntries('listFolder', options, delimiter),
            copy: Effect.fn('ObjectStorage.copy')(
                function* (sourceKey: string, destinationKey: string, { ifNoneMatch, ...options }: Attributes & { readonly ifNoneMatch?: '*' | undefined } = {}) {
                    yield* checkKeys('copy', [sourceKey, destinationKey]);
                    const source = yield* Effect.mapError(provider.head(sourceKey), toError('copy', sourceKey));
                    const [current, overrides] = yield* Effect.all([decodeAttributes(source), decodeAttributes(options)]);
                    const attributes = { ...current, ...overrides };
                    const keyOf = Match.type<Failure>().pipe(
                        Match.tag('NotFound', () => sourceKey),
                        Match.tag('PreconditionFailed', () => (ifNoneMatch === undefined ? sourceKey : destinationKey)),
                        Match.orElse(() => destinationKey),
                    );
                    return yield* provider.copy === undefined
                        ? Effect.flatMap(get(sourceKey, { ifMatch: source.etag }), ({ info, stream }) => put(destinationKey, stream, { ...attributes, ifNoneMatch, size: info.size }))
                        : provider.copy(source, destinationKey, { attributes, replaces: Array.isReadonlyArrayNonEmpty(Struct.keys(overrides)), condition: { ...(ifNoneMatch !== undefined && { ifNoneMatch }) } }).pipe(
                              Effect.flatMap((answer) => decodeInfo({ size: source.size, ...answer, key: destinationKey })),
                              Effect.mapError((failure) => toError('copy', keyOf(failure))(failure)),
                          );
                },
                Effect.mapError(({ reason, cause, key }) => ObjectStorageError.of(reason, 'copy', cause, { key })),
            ),
            delete: Effect.fn('ObjectStorage.delete')((keys: string | readonly string[], { concurrency = 16 }: { readonly concurrency?: number | undefined } = {}) =>
                Effect.andThen(
                    checkKeys('delete', Array.ensure(keys)),
                    Effect.forEach(Array.chunksOf(Array.ensure(keys), provider.delete.limit), (chunk) => Effect.mapError(provider.delete.run(chunk), toError('delete', chunk.length === 1 ? chunk[0] : undefined)), { concurrency, discard: true }),
                ),
            ),
            abortUpload: Effect.fn('ObjectStorage.abortUpload')((key: string, uploadId: string) =>
                checkKeys('abortUpload', [key]).pipe(
                    Effect.andThen(requireSupport(provider.abortUpload, 'abortUpload', key)),
                    Effect.flatMap((abort) => Effect.mapError(abort(key, uploadId), toError('abortUpload', key))),
                    Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.void),
                    Effect.asVoid,
                ),
            ),
            endpoint: Effect.flatMap(requireSupport(provider.endpoint, 'endpoint'), Effect.mapError(toError('endpoint'))),

            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const read = <A>(key: string, effect: Effect.Effect<A, ObjectStorageError>, signal: AbortSignal | undefined) =>
                    effect.pipe(
                        Effect.catch((error) =>
                            Effect.flatMap(Clock.currentTimeMillis, (now) =>
                                Effect.fail(
                                    ObjectStorageError.fields.reason.matchOrElse(
                                        error.reason,
                                        {
                                            NotFound: () => new ObjectNotFoundError(key, error),
                                            InvalidKey: () => new ObjectNotFoundError(key, ObjectStorageError.of({ _tag: 'NotFound' }, error.subject, error, { key })),
                                            PreconditionFailed: () => new ObjectChangedError(key, error),
                                            Throttled: ({ retryAfter }) => new StoreUnavailableError(key, { cause: error, ...Record.getSomes({ retryAfterSeconds: Option.map(retryAfter, (after) => Math.ceil(Duration.toSeconds(Headers.retryAfterDelay(after, now)))) }) }),
                                        },
                                        () => error,
                                    ),
                                ),
                            ),
                        ),
                        (reading) => Effect.runPromiseWith(context)(reading, { signal }),
                    );
                const store: ObjectStore = {
                    pinsReads: true,
                    authoritativeRange: true,
                    headObject: (key, { signal } = {}) => read(key, Effect.map(stat('head', key), toStoreMetadata), signal),
                    getObject: (key, { range, ifMatch, signal } = {}) =>
                        read(
                            key,
                            Effect.map(get(key, { range, ifMatch }), ({ info, range: servedRange, stream }) => {
                                const metadata = toStoreMetadata(info);
                                return { ...metadata, totalSize: metadata.contentLength, ...(servedRange !== undefined && { range: servedRange, contentLength: servedRange.end - servedRange.start + 1 }), body: stream.pipe(Stream.toReadableStreamWith(context, { signal }), toObjectBody) };
                            }),
                            signal,
                        ),
                    ...(provider.sign !== undefined && {
                        createSignedUrl: (key, { expiresInSeconds, downloadFilename = 'download', cacheControl, signal }) =>
                            read(key, sign(PresignedUrl.Request.cases.GetObject.make({ key, filename: downloadFilename }), { expiresIn: Duration.seconds(expiresInSeconds), contentType: 'application/octet-stream', cacheControl }).pipe(Effect.map(({ url }) => ({ ok: true as const, url }))), signal),
                    }),
                };
                const respond = serveObject(store, {
                    ...options,
                    onError: (error) => {
                        const cause = Predicate.hasProperty(error, 'cause') && isStorageError(error.cause) ? error.cause : error;
                        const severity = isStorageError(cause) ? cause[ErrorReporter.severity] : 'Error';
                        Effect.runSyncWith(context)(LogLevel.isGreaterThan(severity, 'Info') ? Effect.logWithLevel(severity)(Cause.fail(cause)) : Effect.void);
                    },
                });
                const signals = Option.toArray(Option.liftPredicate(request.source, (source) => source instanceof globalThis.Request)).map(Struct.get('signal'));
                return HttpServerResponse.fromWeb(yield* Effect.promise((signal) => respond({ method: request.method, headers: { get: (name) => Option.getOrNull(Headers.get(request.headers, name)) }, signal: AbortSignal.any([signal, ...signals]) }, object)));
            }),
        });
    },
}) {
    static readonly Entry = Entry;

    static readonly driver = <C, E, R>(open: (config: C) => Effect.Effect<Provider, E, R | Scope.Scope>) => ({
        layer: (config: C) => open(config).pipe(Effect.flatMap(ObjectStorage.make), Layer.effect(ObjectStorage)),
        layerConfig: (config: Config.Config<C>) => config.pipe(Effect.flatMap(open), Effect.flatMap(ObjectStorage.make), Layer.effect(ObjectStorage)),
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePath = Option.liftThrowable(encodeKeyPath);
const isUrlKey = (key: string) => Option.isSome(encodePath(`_/${key}`, { keys: 'verbatim' }));

const isStorageError = Schema.is(ObjectStorageError);
const isByteRange = Schema.is(ByteRange);
const decodeAttributes = Function.flow(Schema.decodeEffect(ObjectInfo.Attributes), Effect.orDie);
const decodeInfo = Function.flow(
    Schema.decodeEffect(ObjectInfo),
    Effect.mapError((cause) => ({ _tag: 'Unavailable' as const, cause })),
);

const toEntry = (entry: typeof ObjectInfo.Encoded | string): Effect.Effect<typeof Entry.Type, Effect.Error<ReturnType<typeof decodeInfo>>> => (Predicate.isString(entry) ? Effect.succeed(Entry.cases.Folder.make({ prefix: entry })) : Effect.map(decodeInfo(entry), (info) => Entry.cases.Object.make({ info })));

const toStoreMetadata = ({ size, lastModified, contentEncoding, ...info }: ObjectInfo) => ({
    ...Struct.pick(info, ['etag', 'digest', 'contentType']),
    contentLength: ByteSize.toNumberUnsafe(size),
    ...Record.getSomes({ contentEncoding: Option.fromUndefinedOr(representationCoding(contentEncoding)), lastModified: Option.map(Option.fromUndefinedOr(lastModified), DateTime.formatIso) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
