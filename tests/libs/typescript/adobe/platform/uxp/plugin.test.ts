import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layerWebSocketConstructor } from '@effect/platform-node/NodeSocket';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Peer } from '@rasm/rpc/transport/peer';
import { UxpHost } from '@rasm/uxp/host';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Array, Cause, Context, Deferred, Effect, flow, Layer, Option, Ref, Schema, type Scope, Stream, Struct } from 'effect';
import { HttpRouter, HttpServer, Url } from 'effect/http';
import { NetAddress } from 'effect/net';
import { RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'http://suite.test';

// --- [MODELS] --------------------------------------------------------------------------

const native = vi.hoisted(() => ({ manifest: vi.fn<() => string>(), setup: vi.fn<(handlers: { readonly plugin: { readonly create: () => Promise<void> } }) => void>() }));
const encodeIdentity = Schema.encodeEffect(UxpManifest.Identity);

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = Peer.listen(UxpPeer.group(UxpPeer.Evaluate.merge(InterfaceDescription.Rpcs)), UxpPeer.listener(ORIGIN)).pipe(Effect.provide(RpcSerialization.layerJson));
const firstClient = (links: Effect.Success<typeof linked>) => links.peers.pipe(Effect.flatMap(flow(Array.head, Effect.fromOption)), Effect.map(Struct.get('client')));
const dialed = Effect.fnUntraced(function* (dialogs: (host: { level: string }) => Effect.Effect<unknown, ObjectModelError, Scope.Scope>, ended: Stream.Stream<never, ObjectModelError>) {
    const ready = yield* Deferred.make<Effect.Success<typeof linked>>();
    const observed = yield* Ref.make<readonly string[]>([]);
    const host = { level: 'interactive' };
    const observe = Effect.suspend(() => Ref.update(observed, Array.append(host.level)).pipe(Effect.as(host.level)));
    const routes = Effect.flatMap(linked, (listened) => Deferred.succeed(ready, listened)).pipe(Layer.effectDiscard);
    const { address } = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build, Effect.map(Context.get(HttpServer.HttpServer)));
    assertTrue(NetAddress.isInetAddress(address), 'UXP peer listener must bind to IP address');
    const links = yield* Deferred.await(ready);
    const sockets = Effect.map(Socket.WebSocketConstructor, (make) => (url: string) => make(Url.setHost(new URL(url), `127.0.0.1:${address.port}`).href, { headers: { origin: ORIGIN } })).pipe(Layer.effect(Socket.WebSocketConstructor), Layer.provide(layerWebSocketConstructor));
    const described = InterfaceDescription.serve({
        describe: () => Effect.map(observe, (level) => InterfaceDescription.make({ containers: [], pointer: { tool: level } })),
        operate: () => Effect.void,
        pointer: observe.pipe(
            Effect.map((tool) => ({ tool })),
            Stream.fromEffect,
        ),
    });
    const created = yield* Deferred.make<void>();
    const identity = yield* encodeIdentity({ id: 'app.rasm.suite', host: { app: 'ID' }, requiredPermissions: { network: { domains: ['https://example.com', 'ws://localhost:7490'] } } });
    const callbacks = new EventTarget();
    vi.stubGlobal('addEventListener', callbacks.addEventListener.bind(callbacks));
    vi.stubGlobal('removeEventListener', callbacks.removeEventListener.bind(callbacks));
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            native.manifest.mockReturnValue(identity);
            native.setup.mockImplementation(({ plugin }) => {
                Deferred.doneUnsafe(created, Effect.promise(plugin.create));
            });
        }),
        () =>
            Effect.sync(() => {
                native.manifest.mockReset();
                native.setup.mockReset();
            }),
    );
    yield* UxpPlugin.serve({
        layer: sockets,
        connect: (manifest) =>
            UxpPeer.connect(manifest, {
                application: Effect.succeed('Suite Host'),
                group: UxpPeer.Evaluate.merge(InterfaceDescription.Rpcs),
                handlers: Layer.merge(
                    UxpPeer.Evaluate.layer(() => Effect.asSome(observe)),
                    described.handlers,
                ),
                events: Stream.mergeAll([described.pointer, ended], { concurrency: 'unbounded' }),
                dialogs: dialogs(host),
            }),
    }).pipe(Effect.forkScoped);
    yield* Deferred.await(created).pipe(Effect.timeout('20 seconds'));
    yield* links.changes.pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead, Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError(`suite plugin linked to no listener on port ${address.port} within 20 seconds`) }));
    return { links, host, seen: Ref.get(observed) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:uxp'), () => ({ default: {}, entrypoints: { setup: native.setup } }));
vi.mock<unknown>(import('adobe:fs'), () => ({ default: { readFileSync: () => native.manifest() } }));

it.live(
    'holds the host dialog suppression over each evaluate and describe it serves and restores the host level after each, the events subscription holding none',
    Effect.fnUntraced(function* () {
        const { links, host, seen } = yield* dialed((held) => UxpHost.preserve(held, { level: 'suppressed' }), Stream.never);
        const client = yield* firstClient(links);
        const evaluated = yield* client.evaluate({ code: 'unused', label: 'Run probe' });
        const between = host.level;
        const described = yield* client.describe({});
        const event = yield* client.events().pipe(Stream.runHead, Effect.timeout('5 seconds'));
        assert.deepStrictEqual(evaluated, { result: Option.some('suppressed') });
        assert.deepStrictEqual(described.pointer, { tool: 'suppressed' });
        assert.deepStrictEqual(event, Option.some({ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'interactive' }) }));
        assert.deepStrictEqual([between, yield* seen, host.level, Array.map(yield* links.peers, Struct.get('requests'))], ['interactive', ['suppressed', 'suppressed', 'interactive'], 'interactive', [new Set(['events', 'evaluate', 'describe', 'operate'])]]);
    }),
);

it.live(
    'fails evaluate and describe with ObjectModelError of refused dialog suppression, decoded by listening side, and runs no handler',
    Effect.fnUntraced(function* () {
        const refusal = ObjectModelError.refused('preferences level')();
        const { links, seen } = yield* dialed(() => refusal, Stream.never);
        const client = yield* firstClient(links);
        const [evaluated, described] = yield* Effect.all([Effect.flip(client.evaluate({ code: 'unused', label: 'Run probe' })), Effect.flip(client.describe({}))]);
        assert.instanceOf(evaluated, ObjectModelError);
        assert.deepStrictEqual([evaluated.message, described.message, yield* seen], [refusal.message, refusal.message, []]);
    }),
);

it.live(
    'fails events subscription with failure of host event stream, listening side reading its message',
    Effect.fnUntraced(function* () {
        const refusal = ObjectModelError.refused('theme updates')();
        const { links } = yield* dialed(() => Effect.void, Stream.fail(refusal));
        const client = yield* firstClient(links);
        const failed = yield* client.events().pipe(Stream.runDrain, Effect.flip, Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError('events subscription ended with no failure within 20 seconds') }));
        assert.strictEqual(failed.message, refusal.message);
    }),
);
