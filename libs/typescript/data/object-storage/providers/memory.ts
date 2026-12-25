import { DateTime, Effect, Function, HashMap, Record, Stream, Struct, SynchronizedRef } from 'effect';
import { Digest } from 'effect/crypto';
import { Base64 } from 'effect/encoding';
import { ObjectInfo } from '#/object-info';
import { ObjectStorage } from '#/storage';

// --- [COMPOSITION] ---------------------------------------------------------------------

const MemoryProvider = ObjectStorage.driver(
    Effect.fnUntraced(function* ({ objects: initial = {} }: { readonly objects?: Record.ReadonlyRecord<string, Uint8Array | string> | undefined }) {
        const digester = yield* Digest.Digest;
        const createObject = (key: string, body: Uint8Array, attributes: typeof ObjectInfo.Attributes.Type = {}) =>
            Effect.zipWith(digester.digest(Digest.sha256, body), DateTime.nowAsDate, (hash, lastModified) => {
                const digest = Base64.encode(hash);
                return { body, info: { ...attributes, key, size: body.byteLength, digest, etag: `"${digest}"`, lastModified } };
            });
        const encoder = new TextEncoder();
        const objects = yield* Effect.forEach(Record.toEntries(initial), ([key, body]) => Effect.map(createObject(key, body instanceof Uint8Array ? body : encoder.encode(body)), (stored) => [key, stored] as const)).pipe(Effect.flatMap(Function.flow(HashMap.fromIterable, SynchronizedRef.make)));
        const find = <A>(stored: HashMap.HashMap<string, A>, key: string) => Effect.fromOption(HashMap.get(stored, key), () => ({ _tag: 'NotFound' as const }));
        return {
            isKey: Function.constTrue,
            head: (key) =>
                SynchronizedRef.get(objects).pipe(
                    Effect.flatMap((stored) => find(stored, key)),
                    Effect.map(Struct.get('info')),
                ),
            get: Effect.fnUntraced(function* (key, options) {
                const { body, info } = yield* find(yield* SynchronizedRef.get(objects), key);
                const range = yield* ObjectInfo.resolveRange(info, options);
                return { info, range, stream: Stream.sync(() => (range === undefined ? body.slice() : body.slice(range.start, range.end + 1))) };
            }),
            list: {
                keys: () =>
                    objects.pipe(
                        SynchronizedRef.get,
                        Effect.map((stored) => [...HashMap.keys(stored)]),
                    ),
            },
            put: Effect.fnUntraced(function* (key, stream, { attributes, condition }) {
                const stored = yield* stream.pipe(
                    Stream.mkUint8Array,
                    Effect.flatMap((body) => createObject(key, body, attributes)),
                );
                yield* SynchronizedRef.updateEffect(objects, (current) => Effect.as(ObjectInfo.checkPreconditions(Effect.map(find(current, key), Struct.get('info')), condition), HashMap.set(current, key, stored)));
                return stored.info;
            }),
            delete: { limit: 1, run: ([key]) => SynchronizedRef.update(objects, HashMap.remove(key)) },
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MemoryProvider };
