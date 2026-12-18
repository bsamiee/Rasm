import { Storage } from '@rasm/web-extension/storage';
import { Array, Effect, Fiber, Match, MutableRef, Option, Predicate, Record, Schema, Stream } from 'effect';
import { expect, it, onTestFinished, vi } from 'vitest';
import { browserExtension } from '#/browser-extension';

// --- [MODELS] --------------------------------------------------------------------------

const VisitsSchema = Schema.Record(Schema.String, Schema.Finite);
const ColorsSchema = Schema.Struct({ seed: Schema.NonEmptyString, accent: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeEvent = <Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []>() => {
    const listeners = new Map<(...args: Args) => void, Extra>();
    return {
        event: {
            addListener: (callback: (...args: Args) => void, ...extra: Extra): void => {
                listeners.set(callback, extra);
            },
            removeListener: (callback: (...args: Args) => void): void => {
                listeners.delete(callback);
            },
        },
        emit: (...args: Args): void => {
            [...listeners.keys()].forEach((listener) => listener(...args));
        },
        size: () => listeners.size,
    };
};

const makeStorageArea = (failWith?: Error) => {
    const store = new Map<string, unknown>();
    const run = <A>(work: () => A): Promise<A> => (failWith === undefined ? Promise.resolve(work()) : Promise.reject(failWith));
    return {
        store,
        area: {
            get: (keys?: string | Record.ReadonlyRecord<string, unknown> | null) =>
                run(() =>
                    Match.value(keys).pipe(
                        Match.when(Predicate.isString, (key) => (store.has(key) ? { [key]: store.get(key) } : {})),
                        Match.when(Predicate.isNullish, () => Record.fromEntries(store.entries())),
                        Match.orElse((defaults) => Record.map(defaults, (fallback, key) => (store.has(key) ? store.get(key) : fallback))),
                    ),
                ),
            set: (items: Record.ReadonlyRecord<string, unknown>) =>
                run(() => {
                    Record.toEntries(items).forEach(([key, value]) => {
                        store.set(key, value);
                    });
                }),
            remove: (keys: string | readonly string[]) =>
                run(() => {
                    (Predicate.isString(keys) ? [keys] : keys).forEach((key) => {
                        store.delete(key);
                    });
                }),
            clear: () =>
                run(() => {
                    store.clear();
                }),
        },
    };
};

const stubStorage = (failWith?: Error) => {
    const sync = makeStorageArea(failWith);
    const local = makeStorageArea(failWith);
    const session = makeStorageArea(failWith);
    vi.stubGlobal('browser', { storage: { sync: sync.area, local: local.area, session: session.area } });
    onTestFinished(() => {
        vi.unstubAllGlobals();
    });
    return { sync, local, session };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('reads, validates, writes, removes, and clears structured values across storage areas', async () => {
    stubStorage();
    const result = await Effect.gen(function* () {
        const missing = yield* Storage.get('session', 'visits', VisitsSchema);
        yield* Storage.set('session', { visits: { '1': 100, '2': 200 }, corrupt: 'not-a-record', extra: true });
        const present = yield* Storage.get('session', 'visits', VisitsSchema);
        const corrupt = yield* Storage.get('session', 'corrupt', VisitsSchema);
        yield* Storage.remove('session', 'corrupt');
        yield* Storage.remove('session', ['visits', 'extra'] as const);
        const removed = yield* Storage.get('session', 'visits', VisitsSchema);

        yield* Storage.set('local', { keep: 'yes', drop: 'no' });
        yield* Storage.clear('local');
        const cleared = yield* Storage.get('local', 'keep', Schema.String);

        const defaults = { seed: '#9580FF', accent: '#9580FF' };
        const initial = yield* Storage.getMany('sync', defaults, ColorsSchema);
        yield* Storage.set('sync', { seed: '#112233' });
        const merged = yield* Storage.getMany('sync', defaults, ColorsSchema);
        yield* Storage.set('sync', { seed: '' });
        const recovered = yield* Storage.getMany('sync', defaults, ColorsSchema);

        return { missing, present, corrupt, removed, cleared, initial, merged, recovered };
    }).pipe(Effect.runPromise);

    expect(result).toStrictEqual({
        missing: Option.none(),
        present: Option.some({ '1': 100, '2': 200 }),
        corrupt: Option.none(),
        removed: Option.none(),
        cleared: Option.none(),
        initial: { seed: '#9580FF', accent: '#9580FF' },
        merged: { seed: '#112233', accent: '#9580FF' },
        recovered: { seed: '#9580FF', accent: '#9580FF' },
    });
});

it('maps rejected storage calls into ExtensionError with Unreadable and Refused reasons', async () => {
    stubStorage(new Error('quota exceeded'));
    const reasons = await Effect.all({
        get: Effect.flip(Storage.get('local', 'k', Schema.String)),
        getMany: Effect.flip(Storage.getMany('sync', { seed: '#000' }, Schema.Struct({ seed: Schema.String }))),
        set: Effect.flip(Storage.set('sync', { seed: '#000' })),
        remove: Effect.flip(Storage.remove('local', 'k')),
        clear: Effect.flip(Storage.clear('session')),
    }).pipe(Effect.runPromise);

    expect({ get: reasons.get.reason._tag, getMany: reasons.getMany.reason._tag, set: reasons.set.reason._tag, remove: reasons.remove.reason._tag, clear: reasons.clear.reason._tag }).toStrictEqual({ get: 'Unreadable', getMany: 'Unreadable', set: 'Refused', remove: 'Refused', clear: 'Refused' });
});

it('survives unrelated or malformed storage changes on Storage.changes without terminating the stream', async () => {
    const onChanged = makeEvent<[changes: Record.ReadonlyRecord<string, chrome.storage.StorageChange>]>();
    const rejected = MutableRef.make<readonly unknown[]>([]);
    vi.stubGlobal('browser', { storage: { sync: { onChanged: onChanged.event } } });
    onTestFinished(() => {
        vi.unstubAllGlobals();
    });

    const TargetChange = Schema.Struct({ seed: Schema.Struct({ newValue: Schema.NonEmptyString }) });
    const received = await Effect.gen(function* () {
        const fiber = yield* Storage.changes('sync', TargetChange, {
            onDecodeError: (changes) => {
                MutableRef.update(rejected, Array.append(changes));
            },
        }).pipe(Stream.take(2), Stream.runCollect, Effect.forkScoped);
        yield* Effect.yieldNow;
        onChanged.emit({ unrelated: { newValue: 123 } });
        onChanged.emit({ seed: { newValue: '#112233' } });
        onChanged.emit({ seed: { newValue: '' } });
        onChanged.emit({ seed: { newValue: '#445566' } });
        return yield* Fiber.join(fiber);
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(received).toStrictEqual([{ seed: { newValue: '#112233' } }, { seed: { newValue: '#445566' } }]);
    expect(MutableRef.get(rejected)).toStrictEqual([{ unrelated: { newValue: 123 } }, { seed: { newValue: '' } }]);
    expect(onChanged.size()).toBe(0);
});

browserExtension.it('persists strings and binaries through Storage.keyValueStore and isolates Storage.changes per area', async ({ page }) => {
    const result = await page.evaluate(() => {
        const { fixture } = globalThis.window;
        const Change = fixture.Schema.Struct({ alpha: fixture.Schema.optionalKey(fixture.Schema.Struct({ newValue: fixture.Schema.optionalKey(fixture.Schema.String) })) });
        return fixture.Effect.runPromise(
            fixture.Effect.scoped(
                fixture.Effect.gen(function* () {
                    const store = yield* fixture.KeyValueStore.KeyValueStore;
                    yield* store.clear;
                    const watched = yield* fixture.Stream.take(fixture.Storage.changes('local', Change), 1).pipe(fixture.Stream.runCollect, fixture.Effect.forkScoped);
                    yield* fixture.Effect.repeat(fixture.Effect.yieldNow, { until: fixture.hasLocalStorageListeners });
                    yield* fixture.Effect.promise(() => fixture.setSessionStorage({ alpha: 'session-only' }));
                    yield* store.set('alpha', 'one');
                    yield* store.set('beta', 'two');
                    yield* store.set('bin', new Uint8Array([4, 8, 15]));
                    yield* fixture.Effect.promise(() => fixture.setLocalStorage({ num: 42 }));
                    const { value, binary, nonString, keys, size } = yield* fixture.Effect.all({ value: store.get('alpha'), binary: store.getUint8Array('bin'), nonString: store.get('num'), keys: store.keys, size: store.size });
                    yield* store.remove('bin');
                    yield* store.clearPrefix('al');
                    const afterPrefix = yield* store.keys;
                    yield* store.clearPrefix('');
                    const afterClearAll = yield* store.keys;
                    const [change] = yield* fixture.Fiber.join(watched);
                    return { value, binary: binary === undefined ? undefined : [...binary], nonString, keys: keys.toSorted(), size, afterPrefix: afterPrefix.toSorted(), afterClearAll, change };
                }),
            ).pipe(fixture.Effect.provide(fixture.Storage.keyValueStore('local'))),
        );
    });

    expect(result).toStrictEqual({ value: 'one', binary: [4, 8, 15], nonString: undefined, keys: ['alpha', 'beta', 'bin', 'num'], size: 4, afterPrefix: ['beta', 'num'], afterClearAll: [], change: { alpha: { newValue: 'one' } } });
});
