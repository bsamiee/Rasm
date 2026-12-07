import { ByteSize, Context, DateTime, Effect, Layer, Option, Record, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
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
                const digester = yield* Digest.Digest;
                const objects: Record<string, Omit<MemoryObject, 'body'> & { readonly body: Uint8Array<ArrayBuffer>; readonly info: Effect.Success<ReturnType<Backend['put']>> }> = {};
                return {
                    objects: memoryStore({ objects }),
                    head: (key) => Effect.sync(() => Option.map(Record.get(objects, key), Struct.get('info'))),
                    get: Effect.fnUntraced(function* (key, options) {
                        const entry = yield* Effect.fromOption(Record.get(objects, key), StorageError.of({ _tag: 'NotFound' }, 'get', key));
                        const { info, range } = yield* ObjectStorage.resolveRead(key, entry.info, options);
                        return { info, stream: Stream.sync(() => Option.match(range, { onNone: () => new Uint8Array(entry.body), onSome: ({ start, end }) => entry.body.slice(start, end + 1) })) };
                    }),
                    put: Effect.fnUntraced(function* (key, bytes, options) {
                        const [hash, lastModified] = yield* Effect.all([digester.digest(Digest.sha256, bytes), DateTime.now]);
                        yield* Effect.when(StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)(), Effect.succeed(ObjectStorage.preconditionFails(Option.map(Record.get(objects, key), Struct.get('info')), options)));
                        const digest = Base64.encode(hash);
                        const etag = `"${digest}"`;
                        const info = { key, size: ByteSize.bytes(bytes.byteLength), contentType: options.contentType, etag, lastModified, contentEncoding: options.contentEncoding, digest, metadata: options.metadata };
                        const object = {
                            body: bytes,
                            etag,
                            lastModified: DateTime.formatIso(lastModified),
                            digest,
                            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
                            info,
                        };
                        Reflect.defineProperty(objects, key, { value: object, writable: true, enumerable: true, configurable: true });
                        return info;
                    }),
                    delete: (key) =>
                        Effect.sync(() => {
                            Reflect.deleteProperty(objects, key);
                        }),
                    list: (options) => Stream.suspend(() => Stream.fromIterable(ObjectStorage.groupEntries(Record.values(objects).map(Struct.get('info')), options))),
                } satisfies Backend;
            }),
        ).pipe(Layer.tap((context) => Effect.forEach(Record.toEntries(initial), ([key, body]) => Context.get(context, ObjectStorage).put(key, body), { discard: true }))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory };
