import { ExtensionError } from '@rasm/web-extension/errors';
import { Scripting } from '@rasm/web-extension/scripting';
import { Array, Effect, Fiber, Logger, MutableRef, Option, Schema, Stream } from 'effect';
import { assert, expect, it, onTestFinished } from 'vitest';
import { browserExtension } from '#/browser-extension';

// --- [MODELS] --------------------------------------------------------------------------

const IncomingFrame = Schema.TaggedUnion({ Ping: { id: Schema.Int }, Done: {} });
const BinaryOutgoing = Schema.TaggedUnion({ Thumb: { url: Schema.String, blob: Schema.instanceOf(Blob) } });
const EncodedOutgoing = Schema.Struct({ count: Schema.FiniteFromString });
const CheckedOutgoing = Schema.Struct({ count: Schema.Int });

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

const makePort = (name: string) => {
    const onMessage = makeEvent<[message: unknown]>();
    const onDisconnect = makeEvent<[]>();
    const posted = MutableRef.make<readonly unknown[]>([]);
    const disconnected = MutableRef.make(false);
    const port: Parameters<typeof Scripting.port>[0] = {
        name,
        onMessage: onMessage.event,
        onDisconnect: onDisconnect.event,
        postMessage: (message: unknown): void => {
            assert.isFalse(MutableRef.get(disconnected), 'Attempting to use a disconnected port object');
            MutableRef.update(posted, Array.append(message));
        },
        disconnect: (): void => {
            MutableRef.set(disconnected, true);
        },
    };
    return {
        port,
        deliver: (message: unknown) => onMessage.emit(message),
        closeRemote: () => {
            MutableRef.set(disconnected, true);
            onDisconnect.emit();
        },
        posted: () => MutableRef.get(posted),
        listenerCounts: () => ({ message: onMessage.size(), disconnect: onDisconnect.size() }),
        isDisconnected: () => MutableRef.get(disconnected),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('survives malformed incoming frames on Scripting.port with and without onDecodeError', async () => {
    const withHook = makePort('host');
    const withoutHook = makePort('silent');
    const rejected = MutableRef.make<readonly { readonly payload: unknown; readonly hasMessage: boolean }[]>([]);

    const result = await Effect.gen(function* () {
        const hooked = yield* Scripting.port(withHook.port, IncomingFrame, {
            onDecodeError: (payload, cause) => {
                MutableRef.update(rejected, Array.append({ payload, hasMessage: cause.message.length > 0 }));
            },
        });
        const silent = yield* Scripting.port(withoutHook.port, IncomingFrame);
        const collectHooked = yield* Stream.runCollect(hooked.messages).pipe(Effect.forkScoped);
        const collectSilent = yield* Stream.runCollect(silent.messages).pipe(Effect.forkScoped);

        withHook.deliver({ _tag: 'Ping', id: 1 });
        withHook.deliver({ _tag: 'Ping', id: 'bad' });
        withHook.deliver(null);
        withHook.deliver({ _tag: 'Ping', id: 2 });
        withHook.closeRemote();

        withoutHook.deliver({ bogus: true });
        withoutHook.deliver({ _tag: 'Done' });
        withoutHook.closeRemote();

        return { hooked: yield* Fiber.join(collectHooked), silent: yield* Fiber.join(collectSilent) };
    }).pipe(Effect.scoped, Effect.provide(Logger.layer([])), Effect.runPromise);

    expect(result).toStrictEqual({
        hooked: [
            { _tag: 'Ping', id: 1 },
            { _tag: 'Ping', id: 2 },
        ],
        silent: [{ _tag: 'Done' }],
    });
    expect(MutableRef.get(rejected)).toStrictEqual([
        { payload: { _tag: 'Ping', id: 'bad' }, hasMessage: true },
        { payload: null, hasMessage: true },
    ]);
    expect(withHook.isDisconnected()).toBe(true);
    expect(withHook.listenerCounts()).toStrictEqual({ message: 0, disconnect: 0 });
});

it('encodes and validates outgoing payloads when outgoing schema is supplied, preserves binary instances, and passes through when omitted', async () => {
    const binary = makePort('binary');
    const encoded = makePort('encoded');
    const checked = makePort('checked');
    const raw = makePort('raw');
    const blob = new Blob(['pixel-data'], { type: 'image/webp' });
    const thumb = BinaryOutgoing.cases.Thumb.make({ url: 'https://example.test', blob });

    const result = await Effect.gen(function* () {
        const binaryChannel = yield* Scripting.port(binary.port, IncomingFrame, { outgoing: BinaryOutgoing });
        const encodedChannel = yield* Scripting.port(encoded.port, IncomingFrame, { outgoing: EncodedOutgoing });
        const checkedChannel = yield* Scripting.port(checked.port, IncomingFrame, { outgoing: CheckedOutgoing });
        const rawChannel = yield* Scripting.port(raw.port, IncomingFrame);

        yield* binaryChannel.send(thumb);
        yield* encodedChannel.send({ count: 42 });
        yield* checkedChannel.send({ count: 7 });
        const invalidOutgoing = yield* Effect.flip(checkedChannel.send({ count: 1.5 }));
        const ping = IncomingFrame.cases.Ping.make({ id: 9 });
        yield* rawChannel.send(ping);
        binary.closeRemote();
        const disconnectedSend = yield* Effect.flip(binaryChannel.send(thumb));
        const [postedBinary] = binary.posted();
        const decodedBinary = yield* Schema.decodeUnknownEffect(BinaryOutgoing)(postedBinary);

        return {
            sameBlob: decodedBinary.blob === blob,
            sameRawReference: raw.posted()[0] === ping,
            encodedPosted: encoded.posted(),
            checkedPosted: checked.posted(),
            invalidIsSchemaError: Schema.isSchemaError(invalidOutgoing),
            disconnectedReason: Option.liftPredicate(disconnectedSend, Schema.is(ExtensionError)).pipe(Option.map(({ reason }) => reason._tag)),
        };
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(result).toStrictEqual({ sameBlob: true, sameRawReference: true, encodedPosted: [{ count: '42' }], checkedPosted: [{ count: 7 }], invalidIsSchemaError: true, disconnectedReason: Option.some('Unavailable') });
});

it('delivers bursts exceeding 64 synchronous frames over Scripting.port with zero dropped messages', async () => {
    const burst = makePort('burst');
    const count = 200;
    const expected = Array.makeBy(count, (id) => ({ _tag: 'Ping' as const, id }));

    const received = await Effect.gen(function* () {
        const channel = yield* Scripting.port(burst.port, IncomingFrame);
        expected.forEach((frame) => burst.deliver(frame));
        burst.closeRemote();
        return yield* Stream.runCollect(channel.messages);
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(received).toStrictEqual(expected);
});

browserExtension.it('executes script files, 0-arg, static-arg, and zoom-callback injections via Scripting.inject', async ({ extension: { context }, page }) => {
    const host = await context.newPage();
    onTestFinished(() => host.close());
    await host.goto(browserExtension.host);

    const result = await page.evaluate(async (url) => {
        const { fixture } = globalThis.window;
        const tabId = await fixture.setZoom(url, 1.5);
        const injected = await fixture.Effect.runPromise(
            fixture.Effect.gen(function* () {
                const script = yield* fixture.Scripting.inject({ tabId }, { kind: 'script', file: 'injected.js' });
                const zeroArg = yield* fixture.Scripting.inject({ tabId }, { kind: 'injection', func: () => document.title });
                const staticArg = yield* fixture.Scripting.inject({ tabId }, { kind: 'injection', func: (tag: string, value: number) => `${tag}:${value}`, args: ['static', 7] });
                const zoomArg = yield* fixture.Scripting.inject({ tabId }, { kind: 'injection', func: (factor: number) => factor * 10, args: (zoom) => [zoom] });
                return { scriptZoom: script.zoom, title: zeroArg.results[0]?.result, labeled: staticArg.results[0]?.result, scaled: zoomArg.results[0]?.result, zoomMatch: zoomArg.zoom };
            }),
        );
        await fixture.setZoom(url, 1);
        return injected;
    }, browserExtension.host);

    expect(result).toStrictEqual({ scriptZoom: 1.5, title: 'Host page', labeled: 'static:7', scaled: 15, zoomMatch: 1.5 });
    await expect(host.evaluate(() => document.documentElement.dataset['scriptRuns'])).resolves.toBe('1');
});

browserExtension.it('streams schema-decoded messages over Scripting.port, disconnects on scope close, and fails send after disconnect', async ({ page }) => {
    const result = await page.evaluate(async () => {
        const { fixture } = globalThis.window;
        const Request = fixture.Schema.Struct({ ping: fixture.Schema.String });
        const Reply = fixture.Schema.Struct({ echo: Request });
        const received = await fixture.Effect.runPromise(
            fixture.Effect.scoped(
                fixture.Effect.gen(function* () {
                    const channel = yield* fixture.Scripting.port(fixture.connect('echo'), Reply, { outgoing: Request });
                    yield* channel.send({ ping: 'ok' });
                    return yield* fixture.Stream.runCollect(channel.messages);
                }),
            ),
        );
        const closed = await fixture.Effect.runPromise(
            fixture.Effect.gen(function* () {
                const scope = yield* fixture.Scope.make();
                const channel = yield* fixture.Scripting.port(fixture.connect('stay'), Request).pipe(fixture.Effect.provideService(fixture.Scope.Scope, scope));
                yield* fixture.Scope.close(scope, fixture.Exit.void);
                const sendFailure = yield* fixture.Effect.flip(channel.send({ ping: 'after-close' }));
                return fixture.Schema.is(fixture.ExtensionError)(sendFailure) ? { isExtensionError: true, reason: sendFailure.reason._tag } : { isExtensionError: false, reason: undefined };
            }),
        );
        return { received, ...closed };
    });

    expect(result).toStrictEqual({ received: [{ echo: { ping: 'ok' } }], isExtensionError: true, reason: 'Unavailable' });
});
