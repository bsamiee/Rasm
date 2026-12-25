import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [TESTS] ---------------------------------------------------------------------------

it('carries a Blob over a port both ways and ends when the other side disconnects', async ({ page }) => {
    const received = await page.evaluate(() => {
        const { Effect, Message, Stream, ExtensionPort } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { messages, send } = yield* ExtensionPort.open(browser.runtime.connect(), { incoming: Message, outgoing: Message });
            yield* send({ _tag: 'Thumbnail', image: new Blob(['ink'], { type: 'image/webp' }) });
            yield* send({ _tag: 'Done' });
            const collected = yield* Stream.runCollect(messages);
            return yield* Effect.forEach(collected, Message.match({ Page: ({ number }) => Effect.succeed({ number }), Thumbnail: ({ image }) => Effect.promise(async () => ({ type: image.type, text: await image.text() })), Done: () => Effect.succeed('done') }));
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(received).toStrictEqual([{ type: 'image/webp', text: 'ink' }, 'done']);
});

it('drops malformed messages between valid ones with a warning naming its port, and keeps reading', async ({ page }) => {
    const observed = await page.evaluate(() => {
        const { Effect, Logger, Message, Stream, ExtensionPort } = globalThis.window.modules;
        const warned = new Set<unknown>();
        const port = browser.runtime.connect({ name: 'sheets' });
        const collected = Effect.gen(function* () {
            const { messages } = yield* ExtensionPort.open(port, { incoming: Message, outgoing: Message });
            [{ _tag: 'Page', number: 0 }, { _tag: 'Page', number: 'one' }, null, { _tag: 'Page', number: -3 }, { _tag: 'Done' }].forEach((message) => port.postMessage(message));
            return yield* Stream.runCollect(messages);
        }).pipe(Effect.scoped, Effect.provide(Logger.layer([Logger.map(Logger.formatStructured, ({ level, annotations }) => warned.add([level, annotations['port']]))])));
        return Effect.runPromise(Effect.map(collected, (accepted) => ({ accepted, warned: [...warned] })));
    });

    expect(observed).toStrictEqual({
        accepted: [{ _tag: 'Page', number: 0 }, { _tag: 'Page', number: -3 }, { _tag: 'Done' }],
        warned: [
            ['WARN', 'sheets'],
            ['WARN', 'sheets'],
        ],
    });
});

it('keeps every message that arrives before it is read', async ({ page }) => {
    const sent = 200;
    const received = await page.evaluate((count) => {
        const { Effect, Message, Stream, ExtensionPort } = globalThis.window.modules;
        const port = browser.runtime.connect();
        return Effect.gen(function* () {
            const { messages } = yield* ExtensionPort.open(port, { incoming: Message, outgoing: Message });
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

it('ends its own messages when it closes, as Chrome tells the other side alone', async ({ page }) => {
    const received = await page.evaluate(() => {
        const { Effect, Message, Stream, ExtensionPort } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { messages, send, close } = yield* ExtensionPort.open(browser.runtime.connect(), { incoming: Message, outgoing: Message });
            yield* send({ _tag: 'Page', number: 1 });
            return yield* messages.pipe(
                Stream.tap(() => close),
                Stream.runCollect,
            );
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(received).toStrictEqual([{ _tag: 'Page', number: 1 }]);
});

it('posts outgoing messages as their schema encodes them, and none it refuses', async ({ page }) => {
    const posted = await page.evaluate(() => {
        const { Effect, Schema, Stream, ExtensionPort } = globalThis.window.modules;
        return Effect.gen(function* () {
            const { messages, send } = yield* ExtensionPort.open(browser.runtime.connect(), { incoming: Schema.Unknown, outgoing: Schema.Struct({ page: Schema.FiniteFromString.check(Schema.isInt()) }) });
            const refused = yield* Effect.flip(send({ page: 1.5 }));
            yield* send({ page: 4 });
            return { refused: refused._tag, first: yield* messages.pipe(Stream.take(1), Stream.runCollect) };
        }).pipe(Effect.scoped, Effect.runPromise);
    });

    expect(posted).toStrictEqual({ refused: 'SchemaError', first: [{ page: '4' }] });
});

it('refuses to send once either side disconnects', async ({ page }) => {
    const refused = await page.evaluate(() => {
        const { Effect, Message, Stream, ExtensionPort } = globalThis.window.modules;
        return Effect.gen(function* () {
            const remote = yield* ExtensionPort.open(browser.runtime.connect(), { incoming: Message, outgoing: Message });
            yield* remote.send({ _tag: 'Done' });
            yield* Stream.runDrain(remote.messages);
            const local = yield* Effect.scoped(ExtensionPort.open(browser.runtime.connect(), { incoming: Message, outgoing: Message }));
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
