import { Storage } from '@rasm/web-extension/storage';
import { Effect, Schema } from 'effect';
import { expect, vi } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { stored: { visits: { drawings: 3 } }, expected: [{ drawings: 3 }] },
    { stored: { visits: 'three' }, expected: [] },
    { stored: {}, expected: [] },
])('reads $expected from $stored', async ({ stored, expected }, { page }) => {
    const read = await page.evaluate(async (items) => {
        const { modules } = globalThis.window;
        await browser.storage.session.set<Record<string, unknown>>({ ...items, unrelated: { visits: 99 } });
        return modules.Storage.get('session', 'visits', modules.Schema.Record(modules.Schema.String, modules.Schema.Finite)).pipe(modules.Effect.map(modules.Option.toArray), modules.Effect.runPromise);
    }, stored);

    expect(read).toStrictEqual(expected);
});

it.for([
    { stored: {}, expected: { seed: 'teal', accent: 'gold' } },
    { stored: { seed: 'ruby' }, expected: { seed: 'ruby', accent: 'gold' } },
    { stored: { seed: '', accent: 'ruby' }, expected: { seed: 'teal', accent: 'gold' } },
])('reads $expected from defaults beneath $stored', async ({ stored, expected }, { page }) => {
    const read = await page.evaluate(async (items) => {
        const { modules } = globalThis.window;
        await browser.storage.sync.set<Record<string, unknown>>({ ...items, spare: 'silver' });
        return modules.Effect.runPromise(modules.Storage.getMany('sync', { seed: 'teal', accent: 'gold' }, modules.Schema.Struct({ seed: modules.Schema.NonEmptyString, accent: modules.Schema.NonEmptyString })));
    }, stored);

    expect(read).toStrictEqual(expected);
});

it.for([
    { keys: 'ink', kept: { teal: 2, gold: 3 } },
    { keys: ['ink', 'teal'], kept: { gold: 3 } },
])('removes $keys alone', async ({ keys, kept }, { page }) => {
    const left = await page.evaluate((removed) => {
        const { modules } = globalThis.window;
        return modules.Storage.set('local', { ink: 1, teal: 2, gold: 3 }).pipe(modules.Effect.andThen(modules.Storage.remove('local', removed)), modules.Effect.andThen(modules.Effect.promise(() => browser.storage.local.get())), modules.Effect.runPromise);
    }, keys);

    expect(left).toStrictEqual(kept);
});

it('clears one area alone', async ({ page }) => {
    const left = await page.evaluate(() => {
        const { modules } = globalThis.window;
        return modules.Effect.all([modules.Storage.set('local', { ink: 1 }), modules.Storage.set('session', { ink: 1 })]).pipe(
            modules.Effect.andThen(modules.Storage.clear('local')),
            modules.Effect.andThen(modules.Effect.all({ local: modules.Effect.promise(() => browser.storage.local.get()), session: modules.Effect.promise(() => browser.storage.session.get()) })),
            modules.Effect.runPromise,
        );
    });

    expect(left).toStrictEqual({ local: {}, session: { ink: 1 } });
});

it('streams changes of its area its schema accepts, and reports the rest', async ({ page }) => {
    const observed = await page.evaluate(() => {
        const { modules } = globalThis.window;
        const refused = new Set<unknown>();
        return modules.Effect.gen(function* () {
            const collected = yield* modules.Storage.changes('local', modules.Schema.Struct({ seed: modules.Schema.Struct({ newValue: modules.Schema.NonEmptyString }) }), {
                onDecodeError: (changes) => {
                    refused.add(changes);
                },
            }).pipe(modules.Stream.take(2), modules.Stream.runCollect, modules.Effect.forkChild({ startImmediately: true }));
            yield* modules.Storage.set('session', { seed: 'gold' });
            yield* modules.Storage.set('local', { seed: 'teal' });
            yield* modules.Storage.set('local', { seed: '' });
            yield* modules.Storage.set('local', { seed: 'ruby' });
            return { accepted: yield* modules.Fiber.join(collected), refused: [...refused] };
        }).pipe(modules.Effect.runPromise);
    });

    expect(observed).toStrictEqual({ accepted: [{ seed: { newValue: 'teal' } }, { seed: { newValue: 'ruby' } }], refused: [{ seed: { oldValue: 'teal', newValue: '' } }] });
});

it('stores text and bytes as a key-value store, and reads other values as missing', async ({ page }) => {
    const read = await page.evaluate(() => {
        const { modules } = globalThis.window;
        return modules.Effect.gen(function* () {
            const store = yield* modules.KeyValueStore.KeyValueStore;
            yield* store.set('text', 'ink');
            yield* store.set('bytes', new Uint8Array([4, 8, 255]));
            yield* modules.Storage.set('local', { number: 42 });
            return { text: yield* store.get('text'), bytes: [...((yield* store.getUint8Array('bytes')) ?? [])], number: [yield* store.get('number')] };
        }).pipe(modules.Effect.provide(modules.Storage.keyValueStore('local')), modules.Effect.runPromise);
    });

    expect(read).toStrictEqual({ text: 'ink', bytes: [4, 8, 255], number: [undefined] });
});

it.for([
    { prefix: 'page/', left: ['ink', 'old/page/1', 'page'] },
    { prefix: 'layer/', left: ['ink', 'old/page/1', 'page', 'page/1', 'page/2'] },
    { prefix: '', left: [] },
])('keeps $left when a key-value store clears prefix "$prefix"', async ({ prefix, left }, { page }) => {
    const kept = await page.evaluate((cleared) => {
        const { modules } = globalThis.window;
        return modules.Effect.gen(function* () {
            const store = yield* modules.KeyValueStore.KeyValueStore;
            yield* modules.Effect.promise(() => browser.storage.local.set({ 'page/1': 'a', 'page/2': 'b', ink: 'c', page: 'd', 'old/page/1': 'e' }));
            yield* store.clearPrefix(cleared);
            return { keys: (yield* store.keys).toSorted(), size: yield* store.size };
        }).pipe(modules.Effect.provide(modules.Storage.keyValueStore('local')), modules.Effect.runPromise);
    }, prefix);

    expect(kept).toStrictEqual({ keys: left, size: left.length });
});

it.for([
    { call: 'get', operation: Storage.get('local', 'ink', Schema.String), reason: 'Unreadable' },
    { call: 'getMany', operation: Storage.getMany('local', { ink: '' }, Schema.Struct({ ink: Schema.String })), reason: 'Unreadable' },
    { call: 'set', operation: Storage.set('local', { ink: '' }), reason: 'Refused' },
    { call: 'remove', operation: Storage.remove('local', 'ink'), reason: 'Refused' },
    { call: 'clear', operation: Storage.clear('local'), reason: 'Refused' },
])('answers $reason when Chrome rejects $call', async ({ operation, reason }) => {
    const reject = () => Promise.reject(new Error('database unavailable'));
    vi.stubGlobal('browser', { storage: { local: { get: reject, set: reject, remove: reject, clear: reject } } });

    await expect(Effect.runPromise(Effect.map(Effect.flip(operation), (refused) => refused.reason._tag))).resolves.toBe(reason);
});
