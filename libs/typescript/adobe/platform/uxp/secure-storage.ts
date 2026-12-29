import { Effect, Layer, UndefinedOr } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { UxpHost } from '#/host';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SecureStorage = {
    layer: UxpHost.useSync(({ uxp }) => {
        const { secureStorage } = uxp.storage;
        const decoder = new TextDecoder();
        const call = <A>(method: string, run: () => Promise<A>, key?: string) => Effect.tryPromise({ try: run, catch: (cause) => new KeyValueStore.KeyValueStoreError({ method, message: `secure storage: ${method} refused`, cause, ...(key !== undefined && { key }) }) });
        const getUint8Array = (key: string) =>
            Effect.map(
                call('get', () => secureStorage.getItem(key), key),
                (bytes: Uint8Array | null) => bytes ?? undefined,
            );
        const keys = Effect.sync(() => Array.from({ length: secureStorage.length }, (_, index) => secureStorage.key(index)));
        return KeyValueStore.make({
            get: (key) =>
                Effect.map(
                    getUint8Array(key),
                    UndefinedOr.map((bytes) => decoder.decode(bytes)),
                ),
            getUint8Array,
            set: (key, value) => call('set', () => secureStorage.setItem(key, value), key),
            remove: (key) => Effect.flatMap(keys, (stored) => (stored.includes(key) ? call('remove', () => secureStorage.removeItem(key), key) : Effect.void)),
            clear: Effect.suspend(() => (secureStorage.length === 0 ? Effect.void : call('clear', () => secureStorage.clear()))),
            size: Effect.sync(() => secureStorage.length),
            keys,
        });
    }).pipe(Layer.effect(KeyValueStore.KeyValueStore)),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SecureStorage };
