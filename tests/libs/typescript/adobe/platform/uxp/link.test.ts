import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { WebSocket } from '@effect/platform-node/NodeWS';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceRpcs } from '@rasm/macos-automation/interface/rpcs';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { ObjectModelError } from '@rasm/object-model/errors';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { Specifier } from '@rasm/object-model/specifier';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import { UxpLink } from '@rasm/uxp/link';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Array, Context, Deferred, Effect, Fiber, Layer, Logger, Option, Queue, Ref, Stream, Struct } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import sharp from 'sharp';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [TYPES] ---------------------------------------------------------------------------

class HostSocket extends WebSocket {
    constructor(url: string) {
        super(url, { headers: { origin: 'file://' } });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveListener = Effect.fnUntraced(function* (options?: Omit<Parameters<typeof UxpPeer.listen<readonly [typeof InterfaceRpcs], string>>[0], 'protocols'>) {
    const ready = yield* Deferred.make<Effect.Success<ReturnType<typeof UxpPeer.listen<readonly [typeof InterfaceRpcs]>>>>();
    const routes = UxpPeer.listen({ ...options, protocols: [InterfaceRpcs] }).pipe(
        Effect.flatMap((listener) => Deferred.succeed(ready, listener)),
        Layer.effectDiscard,
    );
    const { address } = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build, Effect.map(Context.get(HttpServer.HttpServer)));
    assertTrue(NetAddress.isInetAddress(address), 'UXP peer listener must bind to IP address');
    return { ...(yield* Deferred.await(ready)), url: `ws://127.0.0.1:${address.port}` };
});
const buildLink = (domains: Array.NonEmptyReadonlyArray<string>, contract: Layer.Layer<UxpApplication, never, Layer.Success<typeof UxpHost.layer>>, { id = 'app.rasm.suite', ...options }: Parameters<typeof UxpLink.layer<never>>[0] & { readonly id?: string } = {}) =>
    UxpLink.layer(options).pipe(Layer.provide([contract, Layer.succeed(UxpPlugin, { id, host: { app: 'ID' }, requiredPermissions: { network: { domains } } }), Layer.succeed(Socket.WebSocketConstructor, (url) => new HostSocket(url))]), Layer.provide(UxpHost.layer), Layer.build, Effect.map(Context.get(UxpLink)));

const dialPeer = Effect.fnUntraced(function* ({ suppressDialogs, events = Stream.empty, image = new Uint8Array() }: { readonly suppressDialogs?: Effect.Effect<never, ObjectModelError>; readonly events?: Stream.Stream<never, ObjectModelError>; readonly image?: Uint8Array } = {}) {
    const { fs } = yield* fakeUxpRuntime();
    const { url, changes, current } = yield* serveListener();
    const host = { level: 'interactive' };
    const observedLevels = yield* Ref.make<readonly string[]>([]);
    const observe = Effect.suspend(() => Ref.updateAndGet(observedLevels, Array.append(host.level))).pipe(Effect.map(() => host.level));
    const source = new InterfaceSource({ roots: Effect.succeed([]), describe: () => Effect.map(observe, (tool) => InterfaceDescription.make({ containers: [], pointer: { tool } })), operate: () => Effect.void, pointer: Stream.fromEffect(Effect.map(observe, (tool) => ({ tool }))) });
    const contract = yield* Layer.build(
        UxpApplication.layer({ bundle: Effect.succeed('Suite Host'), execute: () => Effect.asSome(observe), render: (_, { nativePath }) => Effect.promise(() => fs.writeFile(nativePath, image)), suppressDialogs: suppressDialogs ?? preserveProperties(host, { level: 'suppressed' }), events }).pipe(
            Layer.provide(UxpHost.layer),
        ),
    );
    const link = yield* buildLink(['https://example.com', url], Layer.succeedContext(contract), { protocols: [source.protocol()] });
    const [{ client, identity, disconnect }] = yield* changes.pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead, Effect.flatMap(Effect.fromOption));
    return { client, identity, disconnect, link, current, url, exclusive: Context.get(contract, UxpApplication).exclusive, levels: Ref.get(observedLevels) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('UxpLink', (suite) => {
    suite.effect(
        'dials the first WebSocket origin of its manifest as its plug-in and application, and offers what they state',
        Effect.fnUntraced(function* () {
            const { identity, link, current, url } = yield* dialPeer();
            assert.deepStrictEqual([link.url.href, identity, yield* link.peer], [`${url}/`, UxpPeer.make({ application: 'Suite Host', plugin: 'app.rasm.suite' }), identity]);
            assert.deepStrictEqual(Array.map(yield* current, Struct.get('requests')), [new Set(['events', 'evaluate', 'render', 'describe', 'operate'])]);
        }),
    );

    suite.effect(
        'holds dialog suppression over each evaluate and describe it serves and restores the host level after each, the events subscription holding none',
        Effect.fnUntraced(function* () {
            const { client, levels } = yield* dialPeer({ events: Stream.never });
            const [evaluation, description, event] = yield* Effect.all([client.evaluate({ code: 'unused', label: 'Run probe' }), client.describe({}), client.events().pipe(Stream.runHead)]);
            assert.deepStrictEqual(evaluation, { result: Option.some('suppressed') });
            assert.deepStrictEqual(description.pointer, { tool: 'suppressed' });
            assert.deepStrictEqual(event, Option.some({ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'interactive' }) }));
            assert.deepStrictEqual(yield* levels, ['suppressed', 'suppressed', 'interactive']);
        }),
    );

    suite.effect(
        'carries a render of two megabytes byte for byte, at its own size on the socket',
        Effect.fnUntraced(function* () {
            const size = { width: 1000, height: 800 };
            const image = new Uint8Array(
                yield* Effect.promise(() =>
                    sharp({ create: { ...size, channels: 3, background: 'white', noise: { type: 'gaussian', mean: 128, sigma: 60 } } })
                        .png()
                        .toBuffer(),
                ),
            );
            const sent = vi.spyOn(HostSocket.prototype, 'send');
            const { client } = yield* dialPeer({ image });
            sent.mockClear();
            assert.deepStrictEqual(yield* client.render({ target: Specifier.make({ steps: [] }) }), { image, ...size });
            assert.isAbove(image.length, 2_000_000);
            assert.closeTo(
                Array.reduce(sent.mock.calls, 0, (total, [frame]) => (ArrayBuffer.isView(frame) ? total + frame.byteLength : total)),
                image.length,
                1000,
            );
        }),
    );

    suite.effect(
        'keeps a peer call waiting while a panel holds the application, and serves events meanwhile',
        Effect.fnUntraced(function* () {
            const { client, exclusive, levels } = yield* dialPeer();
            const [acquisition, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const panel = yield* exclusive.pipe(Effect.andThen(Deferred.succeed(acquisition, undefined)), Effect.andThen(Deferred.await(release)), Effect.scoped, Effect.forkChild);
            yield* Deferred.await(acquisition);
            const evaluating = yield* Effect.forkChild(client.evaluate({ code: 'unused', label: 'Run probe' }), { startImmediately: true });
            assert.isTrue(Option.isSome(yield* client.events().pipe(Stream.runHead)));
            assert.deepStrictEqual(yield* levels, ['suppressed']);
            yield* Deferred.succeed(release, undefined);
            yield* Fiber.join(panel);
            assert.deepStrictEqual([yield* Fiber.join(evaluating), yield* levels], [{ result: Option.some('suppressed') }, ['suppressed', 'suppressed']]);
        }),
    );

    suite.effect(
        'fails evaluate and describe with the refused dialog suppression, decoded by the listening side, and runs no handler',
        Effect.fnUntraced(function* () {
            const refusal = ObjectModelError.refused('preferences level')();
            const { client, levels } = yield* dialPeer({ suppressDialogs: refusal });
            const [evaluation, description] = yield* Effect.all([Effect.flip(client.evaluate({ code: 'unused', label: 'Run probe' })), Effect.flip(client.describe({}))]);
            assert.instanceOf(evaluation, ObjectModelError);
            assert.deepStrictEqual([evaluation.message, description.message, yield* levels], [refusal.message, refusal.message, []]);
        }),
    );

    suite.effect(
        'fails the events subscription with the failure of the host event stream, the listening side reading its message',
        Effect.fnUntraced(function* () {
            const refusal = ObjectModelError.refused('theme updates')();
            const { client } = yield* dialPeer({ events: Stream.fail(refusal) });
            assert.strictEqual((yield* client.events().pipe(Stream.runDrain, Effect.flip)).message, refusal.message);
        }),
    );

    suite.effect(
        'greets each plug-in a server admits, and lists none its check turns away',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            const [connectedPlugins, logs] = yield* Effect.all([Queue.unbounded<string>(), Queue.unbounded<string>()]);
            const { url, current } = yield* serveListener({ authorize: ({ url: requestUrl }) => (requestUrl.includes('app.rasm.suite') ? Effect.void : Effect.fail('unknown plug-in')), onConnection: ({ identity }) => Effect.asVoid(Queue.offer(connectedPlugins, identity.plugin)) });
            const contract = UxpApplication.layer({ bundle: Effect.succeed('Suite Host') });
            yield* buildLink([url], contract, { id: 'app.other' }).pipe(Effect.provide(Logger.layer([Logger.map(Logger.formatSimple, (line) => Queue.offerUnsafe(logs, line))])));
            assert.include(yield* Queue.take(logs), 'peer connection failed');
            yield* buildLink([url], contract);
            assert.deepStrictEqual([yield* Queue.take(connectedPlugins), Array.map(yield* current, Struct.get('key'))], ['app.rasm.suite', ['app.rasm.suite in Suite Host']]);
        }),
    );

    suite.effect(
        'refuses a manifest that lists no WebSocket origin, and dials a stated address without one',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            const { url, changes } = yield* serveListener();
            const contract = UxpApplication.layer({ bundle: Effect.succeed('Suite Host') });
            assert.include((yield* Effect.flip(buildLink(['https://example.com'], contract))).message, 'app.rasm.suite');
            assert.strictEqual((yield* buildLink(['https://example.com'], contract, { url: new URL(url) })).url.href, `${url}/`);
            const [{ requests }] = yield* changes.pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead, Effect.flatMap(Effect.fromOption));
            assert.deepStrictEqual(requests, new Set(['events']));
        }),
    );
});
