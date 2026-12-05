import { ByteSize, DateTime, Effect, Option, type Record, Stream } from 'effect';
import { type MemoryObject, memoryStore } from 'partial-content/memory';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Memory = {
    layer: (initial: Record.ReadonlyRecord<string, Uint8Array | string> = {}) =>
        ObjectStorage.layer(
            Effect.gen(function* () {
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
                    const [hash, now] = yield* Effect.all([
                        Effect.tryPromise({
                            try: () => crypto.subtle.digest('SHA-256', bytes),
                            catch: (cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'put', key, cause }),
                        }),
                        DateTime.now,
                    ]);
                    const existing = entries.get(key);
                    if ((options.ifNoneMatch === '*' && existing !== undefined) || (options.ifMatch !== undefined && (existing === undefined || (options.ifMatch !== '*' && existing.info.etag !== options.ifMatch)))) {
                        return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
                    }
                    return store(key, bytes, new Uint8Array(hash).toBase64(), now, options);
                });
                yield* Effect.forEach(Object.entries(initial), ([key, value]) => put(key, value), { concurrency: 'unbounded', discard: true });
                return {
                    objects: memoryStore({ objects }),
                    head: (key) => Effect.sync(() => Option.fromUndefinedOr(entries.get(key)?.info)),
                    get: Effect.fnUntraced(function* (key, options = {}) {
                        const entry = entries.get(key);
                        if (entry === undefined) {
                            return yield* StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key });
                        }
                        if (options.ifMatch !== undefined && options.ifMatch !== '*' && entry.info.etag !== options.ifMatch) {
                            return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
                        }
                        if (options.range === undefined) {
                            return ObjectStorage.read(entry.info, entry.bytes.byteLength === 0 ? Stream.empty : Stream.suspend(() => Stream.make(new Uint8Array(entry.bytes))));
                        }
                        const { start, end, length } = yield* ObjectStorage.clampRange(key, options.range, entry.info.size);
                        return ObjectStorage.read(
                            { ...entry.info, size: ByteSize.bytes(length) },
                            Stream.suspend(() => Stream.make(entry.bytes.slice(start, end + 1))),
                        );
                    }),
                    put,
                    delete: (key) => Effect.sync(() => remove(key)),
                    deleteMany: (keys) => Effect.sync(() => keys.forEach(remove)),
                    copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
                        const source = entries.get(sourceKey);
                        if (source === undefined) {
                            return yield* StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'copy', key: sourceKey });
                        }
                        const now = yield* DateTime.now;
                        if (options.ifNoneMatch === '*' && entries.has(destinationKey)) {
                            return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'copy', key: destinationKey });
                        }
                        return store(destinationKey, source.bytes, source.info.digest, now, {
                            contentType: options.contentType ?? source.info.contentType,
                            contentEncoding: source.info.contentEncoding,
                            metadata: options.metadata ?? source.info.metadata,
                        });
                    }),
                    list: (options = {}) => Stream.suspend(() => Stream.fromIterable(ObjectStorage.groupEntries(entries.values(), ({ info }) => info.key, options).map((entry) => (entry._tag === 'Prefix' ? entry : { _tag: 'Object' as const, info: entry.item.info })))),
                } satisfies Backend;
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory };
