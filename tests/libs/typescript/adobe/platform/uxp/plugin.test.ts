import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { WebSocket } from '@effect/platform-node/NodeWS';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceRpcs } from '@rasm/macos-automation/interface/rpcs';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { ObjectModelError } from '@rasm/object-model/errors';
import { preserve } from '@rasm/object-model/preserve';
import { Peer } from '@rasm/rpc/transport/peer';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Array, Context, Deferred, Effect, Fiber, Layer, Option, type Record, Ref, Schema, Stream, Struct } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { RpcSerialization } from 'effect/rpc';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeIdentity = Schema.encodeEffect(UxpManifest.Identity);

// --- [TYPES] ---------------------------------------------------------------------------

type Entrypoints = { readonly plugin: { readonly create: () => Promise<void> }; readonly panels: Record.ReadonlyRecord<string, { readonly show: (root: unknown) => Promise<void> }> };

class SuiteHost extends Context.Service<SuiteHost>()('@rasm/test-uxp/plugin.test/SuiteHost', { make: Effect.sync(() => ({ level: 'interactive' })) }) {
    static readonly level = SuiteHost.useSync(Struct.get('level'));
}
class HostSocket extends WebSocket {
    constructor(url: string) {
        super(url, { headers: { origin: UxpPeer.origin } });
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

const native = vi.hoisted(() => ({ manifest: vi.fn<() => string>(), setup: vi.fn<(entrypoints: Entrypoints) => void>() }));
const linked = Peer.listen(UxpPeer.group(UxpPeer.Evaluate.merge(InterfaceRpcs)), UxpPeer.listener()).pipe(Effect.provide(RpcSerialization.layerJson));
const served = Effect.fnUntraced(function* (
    domains: Array.NonEmptyReadonlyArray<string>,
    stated: Partial<Pick<Parameters<typeof UxpPlugin.serve<SuiteHost, SuiteHost['Service'], never, never, never, ObjectModelError>>[0], 'suppressDialogs' | 'events'>> = {},
    panels: NonNullable<Parameters<typeof UxpPlugin.serve<SuiteHost, SuiteHost['Service'], never, never, never, ObjectModelError>>[1]>['panels'] = {},
) {
    const created = yield* Deferred.make<Entrypoints>();
    const observed = yield* Ref.make<readonly string[]>([]);
    const observe = Effect.tap(SuiteHost.level, (level) => Ref.update(observed, Array.append(level)));
    const callbacks = new EventTarget();
    vi.stubGlobal('addEventListener', callbacks.addEventListener.bind(callbacks));
    vi.stubGlobal('removeEventListener', callbacks.removeEventListener.bind(callbacks));
    vi.stubGlobal('WebSocket', HostSocket);
    native.manifest.mockReturnValue(yield* encodeIdentity({ id: 'app.rasm.suite', host: { app: 'ID' }, requiredPermissions: { network: { domains } } }));
    native.setup.mockImplementation((entrypoints) => {
        Deferred.doneUnsafe(created, Effect.as(Effect.promise(entrypoints.plugin.create), entrypoints));
    });
    yield* UxpPlugin.serve(
        Object.assign(SuiteHost, {
            application: Effect.succeed('Suite Host'),
            execute: () => Effect.asSome(observe),
            suppressDialogs: SuiteHost.use((host) => preserve(host, { level: 'suppressed' })),
            interface: new InterfaceSource({
                roots: Effect.succeed([]),
                describe: () => Effect.map(observe, (level) => InterfaceDescription.make({ containers: [], pointer: { tool: level } })),
                operate: () => Effect.void,
                pointer: observe.pipe(
                    Effect.map((tool) => ({ tool })),
                    Stream.fromEffect,
                ),
            }),
            ...stated,
        }),
        { panels },
    ).pipe(Effect.forkScoped);
    return { entrypoints: yield* Deferred.await(created), seen: Ref.get(observed) };
});
const dialed = Effect.fnUntraced(function* (stated?: Parameters<typeof served>[1], panels?: Parameters<typeof served>[2]) {
    const ready = yield* Deferred.make<Effect.Success<typeof linked>>();
    const routes = Effect.flatMap(linked, (listened) => Deferred.succeed(ready, listened)).pipe(Layer.effectDiscard);
    const { address } = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build, Effect.map(Context.get(HttpServer.HttpServer)));
    assertTrue(NetAddress.isInetAddress(address), 'UXP peer listener must bind to IP address');
    const links = yield* Deferred.await(ready);
    const plugin = yield* served(['https://example.com', `ws://127.0.0.1:${address.port}`], stated, panels);
    const [{ client }] = yield* links.changes.pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead, Effect.flatMap(Effect.fromOption));
    return { ...plugin, client, peers: links.peers };
});
vi.mock<unknown>(import('adobe:uxp'), () => ({ default: {}, entrypoints: { setup: native.setup } }));
vi.mock<unknown>(import('adobe:fs'), () => ({ default: { readFileSync: () => native.manifest() } }));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'holds dialog suppression over each evaluate and describe it serves and restores the host level after each, the events subscription holding none',
    Effect.fnUntraced(function* () {
        const { client, peers, seen } = yield* dialed({ events: Stream.never });
        const [evaluated, described, event] = yield* Effect.all([client.evaluate({ code: 'unused', label: 'Run probe' }), client.describe({}), client.events().pipe(Stream.runHead)]);
        assert.deepStrictEqual(evaluated, { result: Option.some('suppressed') });
        assert.deepStrictEqual(described.pointer, { tool: 'suppressed' });
        assert.deepStrictEqual(event, Option.some({ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'interactive' }) }));
        assert.deepStrictEqual([yield* seen, Array.map(yield* peers, Struct.get('requests'))], [['suppressed', 'suppressed', 'interactive'], [new Set(['events', 'evaluate', 'describe', 'operate'])]]);
    }),
);

it.live(
    'keeps a peer call waiting while a panel holds the host for itself',
    Effect.fnUntraced(function* () {
        const [held, release] = yield* Effect.all([Deferred.make<string>(), Deferred.make<void>()]);
        class Root {
            readonly style = {};
        }
        vi.stubGlobal('HTMLElement', Root);
        vi.stubGlobal('document', { theme: { getCurrent: () => 'dark', onUpdated: { addListener: () => undefined, removeListener: () => undefined } } });
        const { client, entrypoints, seen } = yield* dialed(
            {},
            {
                probe: (_, exclusive) =>
                    exclusive.pipe(
                        Effect.andThen(SuiteHost.level),
                        Effect.flatMap((level) => Deferred.succeed(held, level)),
                        Effect.andThen(Deferred.await(release)),
                        Effect.scoped,
                    ),
            },
        );
        const panel = yield* Effect.fromNullishOr(entrypoints.panels['probe']);
        yield* Effect.promise(() => panel.show(new Root()));
        assert.strictEqual(yield* Deferred.await(held), 'suppressed');
        const evaluating = yield* Effect.forkChild(client.evaluate({ code: 'unused', label: 'Run probe' }), { startImmediately: true });
        const [event] = yield* Effect.all([client.events().pipe(Stream.runHead)]);
        assert.deepStrictEqual([Option.isSome(event), yield* seen], [true, ['suppressed']]);
        yield* Deferred.succeed(release, undefined);
        assert.deepStrictEqual(yield* Fiber.join(evaluating), { result: Option.some('suppressed') });
    }),
);

it.live(
    'fails evaluate and describe with the refused dialog suppression, decoded by the listening side, and runs no handler',
    Effect.fnUntraced(function* () {
        const refusal = ObjectModelError.refused('preferences level')();
        const { client, seen } = yield* dialed({ suppressDialogs: refusal });
        const [evaluated, described] = yield* Effect.all([Effect.flip(client.evaluate({ code: 'unused', label: 'Run probe' })), Effect.flip(client.describe({}))]);
        assert.instanceOf(evaluated, ObjectModelError);
        assert.deepStrictEqual([evaluated.message, described.message, yield* seen], [refusal.message, refusal.message, []]);
    }),
);

it.live(
    'fails the events subscription with the failure of the host event stream, the listening side reading its message',
    Effect.fnUntraced(function* () {
        const refusal = ObjectModelError.refused('theme updates')();
        const { client } = yield* dialed({ events: Stream.fail(refusal) });
        assert.strictEqual((yield* client.events().pipe(Stream.runDrain, Effect.flip)).message, refusal.message);
    }),
);
