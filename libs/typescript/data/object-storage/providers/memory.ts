import { ByteSize, Context, DateTime, Effect, Layer, Option, Record, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { type MemoryObject, memoryStore } from 'partial-content/memory';
import { ObjectStorageError } from '#/errors';
import { Provider } from '#/providers/provider';
import { ObjectStorage } from '#/storage';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Memory = {
    layer: (initial: Record.ReadonlyRecord<string, Uint8Array | string> = {}) =>
        Layer.effect(
            ObjectStorage,
            Effect.gen(function* () {
                const digester = yield* Digest.Digest;
                const objects: Record<string, Omit<MemoryObject, 'body'> & { readonly body: Uint8Array<ArrayBuffer>; readonly info: Effect.Success<ReturnType<ObjectStorage['Service']['put']>> }> = {};
                return yield* ObjectStorage.make({
                    objects: memoryStore({ objects }),
                    head: (key) => Effect.sync(() => Option.map(Record.get(objects, key), Struct.get('info'))),
                    get: Effect.fnUntraced(function* (key, options) {
                        const entry = yield* Effect.fromOption(Record.get(objects, key), ObjectStorageError.of({ _tag: 'NotFound' }, 'get', key));
                        const { info, range } = yield* Provider.resolveRead(entry.info, options);
                        return { info, stream: Stream.sync(() => Option.match(range, { onNone: () => new Uint8Array(entry.body), onSome: ({ start, end }) => entry.body.slice(start, end + 1) })) };
                    }),
                    put: Effect.fnUntraced(function* (key, stream, options) {
                        const bytes = yield* Stream.mkUint8Array(stream);
                        const [hash, lastModified] = yield* Effect.all([digester.digest(Digest.sha256, bytes), DateTime.now]);
                        if (Provider.preconditionFails(Option.map(Record.get(objects, key), Struct.get('info')), options)) {
                            return yield* ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)();
                        }
                        const digest = Base64.encode(hash);
                        const info = { key, size: ByteSize.bytes(bytes.byteLength), contentType: options.contentType, etag: `"${digest}"`, lastModified, contentEncoding: options.contentEncoding, digest, metadata: options.metadata };
                        Reflect.defineProperty(objects, key, {
                            value: { ...Record.getSomes({ contentType: Option.fromUndefinedOr(options.contentType), contentEncoding: Option.fromUndefinedOr(options.contentEncoding) }), body: bytes, etag: info.etag, lastModified: DateTime.formatIso(lastModified), digest, info },
                            writable: true,
                            enumerable: true,
                            configurable: true,
                        });
                        return info;
                    }),
                    delete: (key) =>
                        Effect.sync(() => {
                            Reflect.deleteProperty(objects, key);
                        }),
                    list: (options) => Stream.suspend(() => Stream.fromIterable(Provider.groupEntries(Record.values(objects).map(Struct.get('info')), options))),
                });
            }),
        ).pipe(Layer.tap((context) => Effect.forEach(Record.toEntries(initial), ([key, body]) => Context.get(context, ObjectStorage).put(key, body), { discard: true }))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory };
