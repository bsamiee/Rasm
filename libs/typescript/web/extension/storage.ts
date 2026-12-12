import { Array, Effect, Layer, Predicate, Queue, type Record, Schema, Stream, UndefinedOr } from 'effect';
import { KeyValueStore } from 'effect/persistence';

// --- [OPERATIONS] ----------------------------------------------------------------------

const failed = (area: Exclude<chrome.storage.AreaName, 'managed'>, method: string, key?: string) => (cause: unknown) => new KeyValueStore.KeyValueStoreError({ method, ...UndefinedOr.map(key, (value) => ({ key: value })), message: `storage.${area} ${method}${key === undefined ? '' : ` ${key}`} failed`, cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Storage = {
    keyValueStore: (area: Exclude<chrome.storage.AreaName, 'managed'>): Layer.Layer<KeyValueStore.KeyValueStore> =>
        Layer.sync(KeyValueStore.KeyValueStore, () => {
            const storage = browser.storage[area];
            const keys = (method: string, key?: string) => Effect.tryPromise({ try: () => storage.getKeys(), catch: failed(area, method, key) });
            const clear = (method: string, key?: string) => Effect.tryPromise({ try: () => storage.clear(), catch: failed(area, method, key) });
            return KeyValueStore.makeStringOnly({
                get: (key) => Effect.tryPromise({ try: () => storage.get<Record.ReadonlyRecord<string, unknown>>(key), catch: failed(area, 'get', key) }).pipe(Effect.map((items) => (Predicate.isString(items[key]) ? items[key] : undefined))),
                set: (key, value) => Effect.tryPromise({ try: () => storage.set({ [key]: value }), catch: failed(area, 'set', key) }),
                remove: (key) => Effect.tryPromise({ try: () => storage.remove(key), catch: failed(area, 'remove', key) }),
                clear: clear('clear'),
                clearPrefix: (prefix) =>
                    prefix === ''
                        ? clear('clearPrefix', prefix)
                        : Effect.flatMap(keys('clearPrefix', prefix), (names) =>
                              Array.match(
                                  names.filter((name) => name.startsWith(prefix)),
                                  { onEmpty: () => Effect.void, onNonEmpty: (matched) => Effect.tryPromise({ try: () => storage.remove(matched), catch: failed(area, 'clearPrefix', prefix) }) },
                              ),
                          ),
                keys: keys('keys'),
                size: Effect.map(keys('size'), (names) => names.length),
            });
        }),
    changes: <S extends Schema.Top>(area: chrome.storage.AreaName, schema: S): Stream.Stream<S['Type'], Schema.SchemaError, S['DecodingServices']> => {
        const decode = Schema.decodeUnknownEffect(schema);
        return Stream.callback<Record.ReadonlyRecord<string, chrome.storage.StorageChange>>((queue) => {
            const listener = (changes: Record.ReadonlyRecord<string, chrome.storage.StorageChange>): void => {
                Queue.offerUnsafe(queue, changes);
            };
            return Effect.acquireRelease(
                Effect.sync(() => browser.storage[area].onChanged.addListener(listener)),
                () => Effect.sync(() => browser.storage[area].onChanged.removeListener(listener)),
            );
        }).pipe(Stream.mapEffect((changes) => decode(changes)));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Storage };
