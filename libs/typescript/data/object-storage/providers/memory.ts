import { Boolean, ByteSize, Context, DateTime, Effect, Layer, Option, Record, Stream } from 'effect';
import { Digest } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { type MemoryObject, memoryStore } from 'partial-content/memory';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const digestService = Layer.build(Digest.layerWebCrypto).pipe(Effect.scoped, Effect.map(Context.get(Digest.Digest)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readRange = (key: string, info: Option.Option.Value<Effect.Success<ReturnType<Backend['head']>>>, bytes: Uint8Array<ArrayBuffer>, range: { readonly start: number; readonly end?: number }) =>
    ObjectStorage.clampRange(key, range, info.size).pipe(
        Effect.map(({ start, end, length }) =>
            ObjectStorage.read(
                { ...info, size: ByteSize.bytes(length) },
                Stream.suspend(() => Stream.make(bytes.slice(start, end + 1))),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Memory = {
    layer: (initial: Record.ReadonlyRecord<string, Uint8Array | string> = {}) =>
        ObjectStorage.layer(
            Effect.gen(function* () {
                const digester = yield* digestService;
                const objects: Record<string, MemoryObject> = {};
                const entries = new Map<string, { readonly info: Option.Option.Value<Effect.Success<ReturnType<Backend['head']>>> & { readonly digest: string; readonly etag: string }; readonly bytes: Uint8Array<ArrayBuffer> }>();
                const store = (
                    key: string,
                    bytes: Uint8Array<ArrayBuffer>,
                    digest: string,
                    lastModified: DateTime.Utc,
                    metadata: {
                        readonly contentType?: string | undefined;
                        readonly contentEncoding?: string | undefined;
                        readonly metadata?: Record.ReadonlyRecord<string, string> | undefined;
                    },
                ) => {
                    const etag = `"${digest}"`;
                    const headers = {
                        ...(metadata.contentType === undefined ? {} : { contentType: metadata.contentType }),
                        ...(metadata.contentEncoding === undefined ? {} : { contentEncoding: metadata.contentEncoding }),
                    };
                    const info = {
                        key,
                        size: ByteSize.bytes(bytes.byteLength),
                        etag,
                        lastModified,
                        digest,
                        ...headers,
                        ...(metadata.metadata === undefined ? {} : { metadata: { ...metadata.metadata } }),
                    };
                    const object: MemoryObject = { body: bytes, etag, lastModified: DateTime.formatIso(lastModified), digest, ...headers };
                    Reflect.defineProperty(objects, key, { value: object, writable: true, enumerable: true, configurable: true });
                    entries.set(key, { info, bytes });
                    return info;
                };
                const remove = (key: string) => {
                    Reflect.deleteProperty(objects, key);
                    entries.delete(key);
                };
                const put: Backend['put'] = Effect.fnUntraced(function* (key, body, options = {}) {
                    const bytes = yield* ObjectStorage.toBytes(body);
                    const [hash, now] = yield* Effect.all([digester.digest(Digest.sha256, bytes), DateTime.now]);
                    const existing = entries.get(key);
                    const preconditionFailed = (options.ifNoneMatch === '*' && existing !== undefined) || (options.ifMatch !== undefined && (existing === undefined || (options.ifMatch !== '*' && existing.info.etag !== options.ifMatch)));
                    return yield* Boolean.match(preconditionFailed, {
                        onTrue: () => StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key }),
                        onFalse: () => Effect.succeed(store(key, bytes, Base64.encode(hash), now, options)),
                    });
                });
                yield* Effect.forEach(Record.toEntries(initial), ([key, value]) => put(key, value), { concurrency: 'unbounded', discard: true });
                return {
                    objects: memoryStore({ objects }),
                    head: (key) => Effect.sync(() => Option.fromUndefinedOr(entries.get(key)?.info)),
                    get: Effect.fnUntraced(function* (key, options = {}) {
                        const entry = yield* Option.fromUndefinedOr(entries.get(key)).pipe(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key })));
                        yield* Boolean.match(options.ifMatch !== undefined && options.ifMatch !== '*' && entry.info.etag !== options.ifMatch, {
                            onTrue: () => StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key }),
                            onFalse: () => Effect.void,
                        });
                        return yield* Option.fromUndefinedOr(options.range).pipe(
                            Option.match({
                                onNone: () => Effect.succeed(ObjectStorage.read(entry.info, entry.bytes.byteLength === 0 ? Stream.empty : Stream.suspend(() => Stream.make(new Uint8Array(entry.bytes))))),
                                onSome: (range) => readRange(key, entry.info, entry.bytes, range),
                            }),
                        );
                    }),
                    put,
                    delete: (key) => Effect.sync(() => remove(key)),
                    deleteMany: (keys) => Effect.sync(() => keys.forEach(remove)),
                    copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
                        const source = yield* Option.fromUndefinedOr(entries.get(sourceKey)).pipe(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'copy', key: sourceKey })));
                        const now = yield* DateTime.now;
                        return yield* Boolean.match(options.ifNoneMatch === '*' && entries.has(destinationKey), {
                            onTrue: () => StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'copy', key: destinationKey }),
                            onFalse: () =>
                                Effect.succeed(
                                    store(destinationKey, source.bytes, source.info.digest, now, {
                                        contentType: options.contentType ?? source.info.contentType,
                                        contentEncoding: source.info.contentEncoding,
                                        metadata: options.metadata ?? source.info.metadata,
                                    }),
                                ),
                        });
                    }),
                    list: (options = {}) => Stream.suspend(() => Stream.fromIterable(ObjectStorage.groupEntries(entries.values(), ({ info }) => info.key, options).map((entry) => (entry._tag === 'Prefix' ? entry : { _tag: 'Object' as const, info: entry.item.info })))),
                } satisfies Backend;
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory };
