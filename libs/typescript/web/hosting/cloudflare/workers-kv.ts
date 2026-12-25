import { Effect, Layer, Option, Record, Stream } from 'effect';
import { KeyValueStore } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const kvError = (fields: { readonly method: string; readonly key?: string }) => (cause: unknown) => new KeyValueStore.KeyValueStoreError({ ...fields, message: `KV ${Record.values<string, string>(fields).join(' ')} failed`, cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

const WorkersKv = {
    layer: (namespace: KVNamespace) => {
        const listKeys = (method: string, options?: KVNamespaceListOptions) =>
            Stream.paginate<string | null, string, KeyValueStore.KeyValueStoreError>(null, (cursor) =>
                Effect.tryPromise({ try: () => namespace.list({ ...options, cursor }), catch: kvError({ method }) }).pipe(
                    Effect.map((page) => [page.keys.map(({ name }) => name), page.list_complete ? Option.none() : Option.liftPredicate(page.cursor, (nextCursor) => nextCursor !== '' && nextCursor !== cursor)] as const),
                ),
            );
        const deleteKeys = (method: string, options?: KVNamespaceListOptions) =>
            listKeys(method, options).pipe(
                Stream.mapEffect((key) => Effect.tryPromise({ try: () => namespace.delete(key), catch: kvError({ method, key }) }), { concurrency: 'unbounded' }),
                Stream.runDrain,
            );
        return Layer.succeed(
            KeyValueStore.KeyValueStore,
            KeyValueStore.make({
                get: (key) => Effect.tryPromise({ try: () => namespace.get(key, 'text'), catch: kvError({ method: 'get', key }) }).pipe(Effect.map((value) => value ?? undefined)),
                getUint8Array: (key) => Effect.tryPromise({ try: () => namespace.get(key, 'arrayBuffer'), catch: kvError({ method: 'getUint8Array', key }) }).pipe(Effect.map((value) => (value === null ? undefined : new Uint8Array(value)))),
                set: (key, value) => Effect.tryPromise({ try: () => namespace.put(key, value), catch: kvError({ method: 'set', key }) }),
                remove: (key) => Effect.tryPromise({ try: () => namespace.delete(key), catch: kvError({ method: 'remove', key }) }),
                keys: Stream.runCollect(listKeys('keys')),
                isEmpty: Stream.runHead(listKeys('isEmpty', { limit: 1 })).pipe(Effect.map(Option.isNone)),
                size: Stream.runCount(listKeys('size')),
                clear: deleteKeys('clear'),
                clearPrefix: (prefix) => deleteKeys('clearPrefix', { prefix }),
            }),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { WorkersKv };
