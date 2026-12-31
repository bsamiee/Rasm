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
        const objects = yield* Effect.forEach(Record.toEntries(initial), ([key, body]) => Effect.map(createObject(key, body instanceof Uint8Array ? Uint8Array.from(body) : encoder.encode(body)), (stored) => [key, stored] as const)).pipe(Effect.flatMap(Function.flow(HashMap.fromIterable, SynchronizedRef.make)));

        const find = <A>(stored: HashMap.HashMap<string, A>, key: string) => Effect.fromOption(HashMap.get(stored, key), () => ({ _tag: 'NotFound' as const }));
        const lookup = (key: string) => Effect.flatMap(SynchronizedRef.get(objects), (stored) => find(stored, key));

        return {
            isKey: Function.constTrue,
            head: (key) => Effect.map(lookup(key), Struct.get('info')),

            get: Effect.fnUntraced(function* (key, options) {
                const { body, info } = yield* lookup(key);
                const range = yield* ObjectInfo.resolveRange(info, options);
                return { info, range, stream: Stream.sync(() => (range === undefined ? body.slice() : body.slice(range.start, range.end + 1))) };
            }),

            list: { keys: () => Effect.map(SynchronizedRef.get(objects), (stored) => [...HashMap.keys(stored)]) },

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
