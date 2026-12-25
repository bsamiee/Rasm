import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { case: 'defaults for items it lacks', stored: { seed: 'ruby' }, expected: { seed: 'ruby', accent: 'gold' } },
    { case: 'the default of a refused item alone', stored: { seed: '', accent: 'ruby', visits: { drawings: 3 } }, expected: { seed: 'teal', accent: 'ruby', visits: { drawings: 3 } } },
    { case: 'a refused item without a default as absent', stored: { visits: 'three' }, expected: { seed: 'teal', accent: 'gold' } },
])('reads $case', async ({ stored, expected }, { page }) => {
    const read = await page.evaluate(async (items) => {
        const { Effect, Schema, ExtensionStorage } = globalThis.window.modules;
        const textWithDefault = (name: string) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(name)));
        await browser.storage.sync.set<Record<string, unknown>>({ ...items, spare: 'silver' });
        return Effect.runPromise(new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ seed: textWithDefault('teal'), accent: textWithDefault('gold'), visits: Schema.optionalKey(Schema.Record(Schema.String, Schema.Finite)) }) }).get);
    }, stored);

    expect(read).toStrictEqual(expected);
});

it('fails to read an item its schema requires, naming it', async ({ page }) => {
    const refused = await page.evaluate(() => {
        const { Effect, Schema, ExtensionStorage } = globalThis.window.modules;
        return new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ seed: Schema.NonEmptyString }) }).get.pipe(
            Effect.flip,
            Effect.map(({ _tag, message }) => ({ _tag, message })),
            Effect.runPromise,
        );
    });

    expect(refused._tag).toBe('SchemaError');
    expect(refused.message).toContain('"seed"');
});

it('stores items in the JSON their schema encodes, and reads them back in its types', async ({ page }) => {
    const items = await page.evaluate(() => {
        const { Effect, Schema, ExtensionStorage } = globalThis.window.modules;
        const visits = new ExtensionStorage({ area: 'session', schema: Schema.Struct({ last: Schema.DateTimeUtc, pages: Schema.ReadonlySet(Schema.Finite) }) });
        return Effect.gen(function* () {
            yield* visits.set(yield* Schema.decodeEffect(Schema.Struct({ last: Schema.DateTimeUtcFromString, pages: Schema.ReadonlySet(Schema.Finite) }))({ last: '2026-12-24T09:30:00.000Z', pages: new Set([4, 2]) }));
            const { last, pages } = yield* visits.get;
            return { raw: yield* Effect.promise(() => browser.storage.session.get()), last: last.epochMilliseconds, pages: [...pages] };
        }).pipe(Effect.runPromise);
    });

    expect(items).toStrictEqual({ raw: { last: '2026-12-24T09:30:00.000Z', pages: [4, 2] }, last: 1_798_104_600_000, pages: [4, 2] });
});

it('writes the items it is given alone, so a default stays a default', async ({ page }) => {
    const items = await page.evaluate(() => {
        const { Effect, Schema, ExtensionStorage } = globalThis.window.modules;
        const textWithDefault = (name: string) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(name)));
        const colors = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ seed: textWithDefault('teal'), accent: textWithDefault('gold') }) });
        return colors.set({ accent: 'ruby' }).pipe(Effect.andThen(Effect.promise(() => browser.storage.sync.get())), Effect.runPromise);
    });

    expect(items).toStrictEqual({ accent: 'ruby' });
});

it.for([
    { removed: undefined, left: { spare: 3 } },
    { removed: ['ink' as const], left: { teal: 2, spare: 3 } },
])('removes $removed of its items, every one unless told, and no other', async ({ removed, left }, { page }) => {
    const remaining = await page.evaluate(async (names) => {
        const { Effect, Schema, ExtensionStorage } = globalThis.window.modules;
        await browser.storage.local.set({ ink: 1, teal: 2, spare: 3 });
        await Effect.runPromise(new ExtensionStorage({ area: 'local', schema: Schema.Struct({ ink: Schema.Finite, teal: Schema.Finite }) }).remove(names));
        return browser.storage.local.get();
    }, removed);

    expect(remaining).toStrictEqual(left);
});

it('streams its items after each change to one of them, deaf to other items and areas', async ({ page }) => {
    const snapshots = await page.evaluate(() => {
        const { Effect, Queue, Schema, Stream, ExtensionStorage } = globalThis.window.modules;
        return Effect.gen(function* () {
            const reads = yield* Queue.unbounded<unknown>();
            yield* new ExtensionStorage({ area: 'local', schema: Schema.Struct({ seed: Schema.optionalKey(Schema.String) }) }).changes.pipe(
                Stream.runForEach((items) => Queue.offer(reads, items)),
                Effect.forkChild({ startImmediately: true }),
            );
            yield* Effect.promise(() => browser.storage.session.set({ seed: 'gold' }));
            yield* Effect.promise(() => browser.storage.local.set({ spare: 'silver' }));
            yield* Effect.promise(() => browser.storage.local.set({ seed: 'teal' }));
            const changed = yield* Queue.take(reads);
            yield* Effect.promise(() => browser.storage.local.remove('seed'));
            return [changed, yield* Queue.take(reads)];
        }).pipe(Effect.runPromise);
    });

    expect(snapshots).toStrictEqual([{ seed: 'teal' }, {}]);
});

it('follows its items from those it holds, losing no change made as it starts', async ({ page }) => {
    const snapshots = await page.evaluate(() => {
        const { Effect, Schema, Stream, ExtensionStorage } = globalThis.window.modules;
        const settings = new ExtensionStorage({ area: 'local', schema: Schema.Struct({ theme: Schema.String }) });
        return settings.set({ theme: 'light' }).pipe(
            Effect.andThen(
                settings.values.pipe(
                    Stream.tap(({ theme }) => (theme === 'light' ? settings.set({ theme: 'dark' }) : Effect.void)),
                    Stream.take(2),
                    Stream.runCollect,
                ),
            ),
            Effect.runPromise,
        );
    });

    expect(snapshots).toStrictEqual([{ theme: 'light' }, { theme: 'dark' }]);
});

it('answers a refusal when an item exceeds what Chrome syncs, keeping the item it held', async ({ page }) => {
    const { reason, items } = await page.evaluate(() => {
        const { Effect, Schema, ExtensionStorage } = globalThis.window.modules;
        const notes = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ note: Schema.String }) });
        return Effect.gen(function* () {
            yield* notes.set({ note: 'ink' });
            const error = yield* notes.set({ note: 'x'.repeat(browser.storage.sync.QUOTA_BYTES_PER_ITEM) }).pipe(Effect.catchTag('SchemaError', Effect.die), Effect.flip);
            return { reason: error.reason, items: yield* notes.get };
        }).pipe(Effect.runPromise);
    });

    expect(reason).toStrictEqual({ _tag: 'Refused' });
    expect(items).toStrictEqual({ note: 'ink' });
});
