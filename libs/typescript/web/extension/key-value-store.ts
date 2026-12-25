import { Array, Effect, Layer, Predicate } from 'effect';
import { KeyValueStore } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ExtensionKeyValueStore = {
    layer: (area: chrome.storage.AreaName): Layer.Layer<KeyValueStore.KeyValueStore> =>
        Layer.sync(KeyValueStore.KeyValueStore, () => {
            const storage = browser.storage[area];
            const call = <A>(method: string, run: () => Promise<A>, key?: string) => Effect.tryPromise({ try: run, catch: (cause) => new KeyValueStore.KeyValueStoreError({ method, message: `storage.${area} ${method} failed`, cause, ...(key !== undefined && { key }) }) });
            const keys = call('keys', () => storage.getKeys());
            return KeyValueStore.makeStringOnly({
                keys,
                size: Effect.map(keys, Array.length),
                get: (key) => call('get', () => storage.get(key), key).pipe(Effect.map(({ [key]: value }) => (Predicate.isString(value) ? value : undefined))),
                set: (key, value) => call('set', () => storage.set({ [key]: value }), key),
                remove: (key) => call('remove', () => storage.remove(key), key),
                clear: call('clear', () => storage.clear()),
                clearPrefix: (prefix) => Effect.flatMap(keys, (names) => call('clearPrefix', () => storage.remove(names.filter((name) => name.startsWith(prefix))), prefix)),
            });
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionKeyValueStore };
