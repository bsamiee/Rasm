import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('runs a script file in a tab and answers its zoom', async ({ page, website }) => {
    const zoom = await page.evaluate(async (url) => {
        const { Effect, Scripting, findTab, overlay } = globalThis.window.modules;
        const tabId = await findTab(url);
        await browser.tabs.setZoom(tabId, 1.5);
        return Effect.runPromise(Effect.map(Scripting.inject({ tabId }, { kind: 'script', file: overlay }), (injected) => injected.zoom));
    }, website.url());

    expect(zoom).toBe(1.5);
    await expect(website.evaluate(() => document.documentElement.dataset['overlay'])).resolves.toBe('open');
});

it('runs a function in a tab with no arguments, given arguments, and arguments made from its zoom', async ({ page, website }) => {
    const results = await page.evaluate(async (url) => {
        const { Effect, Scripting, findTab } = globalThis.window.modules;
        const tabId = await findTab(url);
        await browser.tabs.setZoom(tabId, 1.5);
        const injected = await Effect.runPromise(
            Effect.all([
                Scripting.inject({ tabId }, { kind: 'injection', func: () => document.title }),
                Scripting.inject({ tabId }, { kind: 'injection', func: (name: string, copies: number) => name.repeat(copies), args: ['ink', 2] }),
                Scripting.inject({ tabId }, { kind: 'injection', func: (width: number) => width, args: (zoom) => [zoom * 10] }),
            ]),
        );
        return injected.map(({ results: [frame] }) => frame?.result);
    }, website.url());

    expect(results).toStrictEqual(['Drawings', 'inkink', 15]);
});

it('carries a Blob over a port both ways and ends when the other side disconnects', async ({ page }) => {
    const received = await page.evaluate(() => {
        const { Effect, Message, Scripting, Stream } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { messages, send } = yield* Scripting.port(browser.runtime.connect(), Message, { outgoing: Message });
            yield* send({ _tag: 'Thumbnail', image: new Blob(['ink'], { type: 'image/webp' }) });
            yield* send({ _tag: 'Done' });
            const collected = yield* Stream.runCollect(messages);
            return yield* Effect.forEach(collected, Message.match({ Page: ({ number }) => Effect.succeed({ number }), Thumbnail: ({ image }) => Effect.promise(async () => ({ type: image.type, text: await image.text() })), Done: () => Effect.succeed('done') }));
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(received).toStrictEqual([{ type: 'image/webp', text: 'ink' }, 'done']);
});

it('keeps reading a port past messages its schema refuses', async ({ page }) => {
    const received = await page.evaluate(() => {
        const { Effect, Message, Scripting, Stream } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { port, messages } = yield* Scripting.port(browser.runtime.connect(), Message);
            [{ _tag: 'Page', number: 'one' }, null, { _tag: 'Page', number: 2 }, { _tag: 'Done' }].forEach((message) => port.postMessage(message));
            return yield* Stream.runCollect(messages);
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(received).toStrictEqual([{ _tag: 'Page', number: 2 }, { _tag: 'Done' }]);
});

it('reports each message its schema refuses to its caller', async ({ page }) => {
    const refused = await page.evaluate(() => {
        const { Effect, Message, Scripting, Stream } = globalThis.window.modules;
        const reported = new Set<unknown>();
        return Effect.gen(function* () {
            const { port, messages } = yield* Scripting.port(browser.runtime.connect(), Message, {
                onDecodeError: (message) => {
                    reported.add(message);
                },
            });
            [{ _tag: 'Page', number: 'one' }, null, { _tag: 'Done' }].forEach((message) => port.postMessage(message));
            yield* Stream.runDrain(messages);
            return [...reported];
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(refused).toStrictEqual([{ _tag: 'Page', number: 'one' }, null]);
});

it('keeps every message that arrives before it reads a port', async ({ page }) => {
    const sent = 200;
    const received = await page.evaluate((count) => {
        const { Effect, Message, Scripting, Stream } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { port, messages } = yield* Scripting.port(browser.runtime.connect(), Message);
            const { promise, resolve } = Promise.withResolvers<unknown>();
            port.onDisconnect.addListener(resolve);
            Array.from({ length: count }, (_, number) => ({ _tag: 'Page', number })).forEach((message) => port.postMessage(message));
            port.postMessage({ _tag: 'Done' });
            yield* Effect.promise(() => promise);
            return yield* Stream.runCollect(messages);
        }).pipe(Effect.scoped, Effect.runPromise);
    }, sent);

    expect(received).toStrictEqual([...Array.from({ length: sent }, (_, number) => ({ _tag: 'Page', number })), { _tag: 'Done' }]);
});

it('posts outgoing messages as their schema encodes them, and none it refuses', async ({ page }) => {
    const posted = await page.evaluate(() => {
        const { Effect, Schema, Scripting, Stream } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { messages, send } = yield* Scripting.port(browser.runtime.connect(), Schema.Unknown, { outgoing: Schema.Struct({ page: Schema.FiniteFromString.check(Schema.isInt()) }) });
            const refused = yield* Effect.flip(send({ page: 1.5 }));
            yield* send({ page: 4 });
            return { refused: refused._tag, first: yield* messages.pipe(Stream.take(1), Stream.runCollect) };
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(posted).toStrictEqual({ refused: 'SchemaError', first: [{ page: '4' }] });
});

it('refuses to send once either side disconnects', async ({ page }) => {
    const refused = await page.evaluate(() => {
        const { Effect, Message, Scripting, Stream } = globalThis.window.modules;
        return Effect.gen(function* () {
            const remote = yield* Scripting.port(browser.runtime.connect(), Message);
            yield* remote.send({ _tag: 'Done' });
            yield* Stream.runDrain(remote.messages);
            const local = yield* Effect.scoped(Scripting.port(browser.runtime.connect(), Message));
            return yield* Effect.forEach([remote, local], ({ send }) =>
                send({ _tag: 'Page', number: 1 }).pipe(
                    Effect.catchTag('SchemaError', Effect.die),
                    Effect.flip,
                    Effect.map(({ reason }) => reason),
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(refused).toStrictEqual([{ _tag: 'Unavailable' }, { _tag: 'Unavailable' }]);
});
