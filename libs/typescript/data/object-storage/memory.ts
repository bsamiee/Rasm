import { ByteSize, DateTime, Effect, Option, Order, type Record, Stream } from 'effect';
import { type MemoryObject, memoryStore } from 'partial-content/memory';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;
type ObjectInfo = Option.Option.Value<Effect.Success<ReturnType<ObjectStorage['Service']['head']>>>;
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sha256Base64 = (bytes: Uint8Array<ArrayBuffer>, key: string) =>
    Effect.tryPromise({
        try: () => crypto.subtle.digest('SHA-256', bytes),
        catch: (cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'put', key, cause }),
    }).pipe(Effect.map((hash) => new Uint8Array(hash).toBase64()));
const makeBackend: (initial?: Record.ReadonlyRecord<string, Uint8Array | string>) => Effect.Effect<Backend, StorageError> = Effect.fnUntraced(function* (initial: Record.ReadonlyRecord<string, Uint8Array | string> = {}) {
    const objects: Record<string, MemoryObject> = {};
    const infoByKey = new Map<string, ObjectInfo>();
    const put: Backend['put'] = Effect.fnUntraced(function* (key, body, options = {}) {
        const existing = infoByKey.get(key);
        if (options.ifNoneMatch === '*' && existing !== undefined) {
            return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
        }
        if (options.ifMatch !== undefined && existing?.etag !== options.ifMatch) {
            return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
        }
        const bytes = yield* ObjectStorage.toBytes(body);
        const [digest, now] = yield* Effect.all([sha256Base64(bytes, key), DateTime.now]);
        const etag = `"${digest}"`;
        const info: ObjectInfo = {
            key,
            size: ByteSize.bytes(bytes.byteLength),
            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
            etag,
            lastModified: now,
            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
            digest,
            ...(options.metadata === undefined ? {} : { metadata: options.metadata }),
        };
        objects[key] = {
            body: bytes,
            etag,
            lastModified: DateTime.formatIso(now),
            digest,
            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
        };
        infoByKey.set(key, info);
        return info;
    });
    yield* Effect.forEach(Object.entries(initial), ([key, value]) => put(key, value), { discard: true });
    const backend: Backend = {
        objects: memoryStore({ objects }),
        head: (key) => Effect.sync(() => Option.fromUndefinedOr(infoByKey.get(key))),
        get: (key, options = {}) =>
            Effect.suspend(() => {
                const info = infoByKey.get(key);
                const stored = objects[key];
                if (info === undefined || stored === undefined) {
                    return StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key });
                }
                if (options.ifMatch !== undefined && info.etag !== options.ifMatch) {
                    return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
                }
                const full = typeof stored.body === 'string' ? new TextEncoder().encode(stored.body) : stored.body;
                const slice = options.range === undefined ? full : full.subarray(options.range.start, options.range.end === undefined ? undefined : options.range.end + 1);
                return Effect.succeed(ObjectStorage.read({ ...info, size: ByteSize.bytes(slice.byteLength) }, Stream.make(slice)));
            }),
        put,
        delete: (key) =>
            Effect.sync(() => {
                Reflect.deleteProperty(objects, key);
                infoByKey.delete(key);
            }),
        deleteMany: (keys) =>
            Effect.sync(() => {
                keys.forEach((key) => {
                    Reflect.deleteProperty(objects, key);
                    infoByKey.delete(key);
                });
            }),
        copy: (sourceKey, destinationKey, options = {}) =>
            Effect.suspend(() => {
                const source = infoByKey.get(sourceKey);
                const stored = objects[sourceKey];
                if (source === undefined || stored === undefined) {
                    return StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'copy', key: sourceKey });
                }
                const contentType = options.contentType ?? source.contentType;
                const metadata = options.metadata ?? source.metadata;
                return put(destinationKey, stored.body, {
                    ...(contentType === undefined ? {} : { contentType }),
                    ...(source.contentEncoding === undefined ? {} : { contentEncoding: source.contentEncoding }),
                    ...(options.ifNoneMatch === undefined ? {} : { ifNoneMatch: options.ifNoneMatch }),
                    ...(metadata === undefined ? {} : { metadata }),
                });
            }),
        list: (options = {}) => {
            const prefix = options.prefix ?? '';
            const { delimiter } = options;
            return Stream.suspend(() => {
                const keys = [...infoByKey.keys()].filter((key) => key.startsWith(prefix)).toSorted(Order.String);
                const seenPrefixes = new Set<string>();
                const entries = keys.flatMap((key): readonly ListEntry[] => {
                    if (delimiter !== undefined) {
                        const cut = key.indexOf(delimiter, prefix.length);
                        if (cut !== -1) {
                            const group = key.slice(0, cut + delimiter.length);
                            if (seenPrefixes.has(group)) {
                                return [];
                            }
                            seenPrefixes.add(group);
                            return [{ _tag: 'Prefix', prefix: group }];
                        }
                    }
                    const info = infoByKey.get(key);
                    return info === undefined ? [] : [{ _tag: 'Object', info }];
                });
                return Stream.fromIterable(options.limit === undefined ? entries : entries.slice(0, options.limit));
            });
        },
    };
    return backend;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Memory = {
    layer: (initial?: Record.ReadonlyRecord<string, Uint8Array | string>) => ObjectStorage.layer(makeBackend(initial)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory };
