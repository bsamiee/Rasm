import { Array, Effect, Layer, Option, Predicate, Record, Result, Schema, Stream, UndefinedOr } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { ExtensionError } from '#/errors';
import { ExtensionEvents } from '#/events';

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
    getMany: <S extends Schema.Top>(area: chrome.storage.AreaName, defaults: S['Type'] & Record.ReadonlyRecord<string, unknown>, schema: S): Effect.Effect<S['Type'], ExtensionError, S['DecodingServices']> =>
        ExtensionError.call<unknown>(`storage.${area} getMany`, () => browser.storage[area].get(defaults), { _tag: 'Unreadable' }).pipe(Effect.flatMap((items) => Schema.decodeUnknownEffect(schema)(items).pipe(Effect.orElseSucceed(() => defaults)))),
    set: (area: Exclude<chrome.storage.AreaName, 'managed'>, entries: Record.ReadonlyRecord<string, unknown>): Effect.Effect<void, ExtensionError> => ExtensionError.call(`storage.${area} set`, () => browser.storage[area].set(entries)),
    remove: (area: Exclude<chrome.storage.AreaName, 'managed'>, keys: string | readonly string[]): Effect.Effect<void, ExtensionError> => ExtensionError.call(`storage.${area} remove`, () => browser.storage[area].remove(Array.ensure(keys))),
    clear: (area: Exclude<chrome.storage.AreaName, 'managed'>): Effect.Effect<void, ExtensionError> => ExtensionError.call(`storage.${area} clear`, () => browser.storage[area].clear()),
    keyValueStore: (area: Exclude<chrome.storage.AreaName, 'managed'>): Layer.Layer<KeyValueStore.KeyValueStore> =>
        Layer.sync(KeyValueStore.KeyValueStore, () => {
            const storage = browser.storage[area];
            const call = <A>(method: string, run: () => Promise<A>, key?: string) =>
                Effect.tryPromise({
                    try: run,
                    catch: (cause) =>
                        new KeyValueStore.KeyValueStoreError({
                            method,
                            ...UndefinedOr.map(key, (value) => ({ key: value })),
                            message: `storage.${area} ${method}${UndefinedOr.match(key, { onUndefined: () => '', onDefined: (value) => ` ${value}` })} failed`,
                            cause,
                        }),
                });
            return KeyValueStore.makeStringOnly({
                get: (key) => call('get', () => storage.get<Record.ReadonlyRecord<string, unknown>>(key), key).pipe(Effect.map((items) => (Predicate.isString(items[key]) ? items[key] : undefined))),
                set: (key, value) => call('set', () => storage.set({ [key]: value }), key),
                remove: (key) => call('remove', () => storage.remove(key), key),
                clear: call('clear', () => storage.clear()),
                clearPrefix: (prefix) =>
                    prefix === ''
                        ? call('clearPrefix', () => storage.clear(), prefix)
                        : Effect.flatMap(
                              call('clearPrefix', () => storage.getKeys(), prefix),
                              (names) =>
                                  Array.match(
                                      names.filter((name) => name.startsWith(prefix)),
                                      { onEmpty: () => Effect.void, onNonEmpty: (matched) => call('clearPrefix', () => storage.remove(matched), prefix) },
                                  ),
                          ),
                keys: call('keys', () => storage.getKeys()),
                size: Effect.map(
                    call('size', () => storage.getKeys()),
                    (names) => names.length,
                ),
            });
        }),
    changes: <S extends Schema.Top>(
        area: chrome.storage.AreaName,
        schema: S,
        {
            onDecodeError,
        }: {
            readonly onDecodeError?: (changes: Record.ReadonlyRecord<string, chrome.storage.StorageChange>, cause: Schema.SchemaError) => void;
        } = {},
    ): Stream.Stream<S['Type'], never, S['DecodingServices']> => {
        const decode = Schema.decodeUnknownEffect(schema);
        return ExtensionEvents.stream(browser.storage[area].onChanged).pipe(
            Stream.filterMapEffect(([changes]) =>
                decode(changes).pipe(
                    Effect.map(Result.succeed),
                    Effect.catch((error) =>
                        UndefinedOr.match(onDecodeError, {
                            onUndefined: () => Effect.logWarning('Dropped malformed storage change').pipe(Effect.annotateLogs({ area, error })),
                            onDefined: (report) => Effect.sync(() => report(changes, error)),
                        }).pipe(Effect.as(Result.failVoid)),
                    ),
                ),
            ),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Storage };
