import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [TESTS] ---------------------------------------------------------------------------

it('stores text and bytes as a key-value store, and reads other values as missing', async ({ page }) => {
    const read = await page.evaluate(() => {
        const { modules } = globalThis.window;
        return modules.Effect.gen(function* () {
            const store = yield* modules.KeyValueStore.KeyValueStore;
            yield* store.set('text', 'ink');
            yield* store.set('bytes', new Uint8Array([4, 8, 255]));
            yield* modules.Effect.promise(() => browser.storage.local.set({ number: 42 }));
            return { text: yield* store.get('text'), bytes: [...((yield* store.getUint8Array('bytes')) ?? [])], number: [yield* store.get('number')] };
        }).pipe(modules.Effect.provide(modules.ExtensionKeyValueStore.layer('local')), modules.Effect.runPromise);
    });

    expect(read).toStrictEqual({ text: 'ink', bytes: [4, 8, 255], number: [undefined] });
});

it.for([
    { prefix: 'page/', left: ['ink', 'old/page/1', 'page'] },
    { prefix: 'layer/', left: ['ink', 'old/page/1', 'page', 'page/1', 'page/2'] },
    { prefix: '', left: [] },
])('keeps $left when a key-value store clears prefix "$prefix"', async ({ prefix, left }, { page }) => {
    const remaining = await page.evaluate((cleared) => {
        const { modules } = globalThis.window;
        return modules.Effect.gen(function* () {
            const store = yield* modules.KeyValueStore.KeyValueStore;
            yield* modules.Effect.promise(() => browser.storage.local.set({ 'page/1': 'a', 'page/2': 'b', ink: 'c', page: 'd', 'old/page/1': 'e' }));
            yield* store.clearPrefix(cleared);
            return { keys: (yield* store.keys).toSorted(), size: yield* store.size };
        }).pipe(modules.Effect.provide(modules.ExtensionKeyValueStore.layer('local')), modules.Effect.runPromise);
    }, prefix);

    expect(remaining).toStrictEqual({ keys: left, size: left.length });
});
