import { Array, Effect, Layer, Option, Predicate, Queue, Record, Schema, Stream, UndefinedOr } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { ExtensionError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type WritableArea = Exclude<chrome.storage.AreaName, 'managed'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const failed = (area: WritableArea, method: string, key?: string) => (cause: unknown) => new KeyValueStore.KeyValueStoreError({ method, ...UndefinedOr.map(key, (value) => ({ key: value })), message: `storage.${area} ${method}${key === undefined ? '' : ` ${key}`} failed`, cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Storage = {
    get: <S extends Schema.Top>(area: chrome.storage.AreaName, key: string, schema: S): Effect.Effect<Option.Option<S['Type']>, ExtensionError, S['DecodingServices']> =>
        ExtensionError.call(`storage.${area} get ${key}`, () => browser.storage[area].get<Record.ReadonlyRecord<string, unknown>>(key), { _tag: 'Unreadable' }).pipe(
            Effect.flatMap((items) =>
                Option.match(Record.get(items, key), {
                    onNone: () => Effect.succeed(Option.none<S['Type']>()),
                    onSome: (value) => Effect.option(Schema.decodeUnknownEffect(schema)(value)),
                }),
            ),
        ),
    getMany: <T extends Record.ReadonlyRecord<string, unknown>, S extends Schema.ConstraintDecoder<T, unknown> = Schema.ConstraintDecoder<T, never>>(area: chrome.storage.AreaName, defaults: T, schema?: S): Effect.Effect<T, ExtensionError, S['DecodingServices']> =>
        ExtensionError.call(`storage.${area} getMany`, () => browser.storage[area].get<T>(defaults), { _tag: 'Unreadable' }).pipe(
            Effect.flatMap((items) =>
                UndefinedOr.match(schema, {
                    onUndefined: () => Effect.succeed(items),
                    onDefined: (decoder) => Schema.decodeUnknownEffect(decoder)(items).pipe(Effect.orElseSucceed(() => defaults)),
                }),
            ),
        ),
    set: (area: WritableArea, entries: Record.ReadonlyRecord<string, unknown>): Effect.Effect<void, ExtensionError> => ExtensionError.call(`storage.${area} set`, () => browser.storage[area].set(entries)),
    remove: (area: WritableArea, keys: string | readonly string[]): Effect.Effect<void, ExtensionError> => ExtensionError.call(`storage.${area} remove`, () => browser.storage[area].remove(Predicate.isString(keys) ? keys : [...keys])),
    clear: (area: WritableArea): Effect.Effect<void, ExtensionError> => ExtensionError.call(`storage.${area} clear`, () => browser.storage[area].clear()),
    keyValueStore: (area: WritableArea): Layer.Layer<KeyValueStore.KeyValueStore> =>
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
