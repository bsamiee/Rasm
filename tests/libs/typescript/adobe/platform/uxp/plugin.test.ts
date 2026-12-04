import { createServer } from 'node:http';
import { layer as served } from '@effect/platform-node/NodeHttpServer';
import { layerWebSocketConstructor } from '@effect/platform-node/NodeSocket';
import { assert, it } from '@effect/vitest';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Containment } from '@rasm/object-model/containment';
import { HostError } from '@rasm/object-model/host-error';
import { Peer } from '@rasm/rpc/peer';
import { UxpHost, UxpPlugin } from '@rasm/uxp/plugin';
import { Dialogs, Evaluation, UxpPeer } from '@rasm/uxp/requests';
import { Array, Cause, Context, Deferred, Effect, flow, Layer, MutableRef, Option, Record, Schema, type Scope, Stream, Struct } from 'effect';
import { HttpRouter, HttpServer, Url } from 'effect/http';
import { RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'http://suite.test';
const DIALOGS = Record.fromIterableWith(['alert', 'confirm', 'prompt'], (name) => [
    name,
    () => {
        throw new Error(`host ${name}`);
    },
]);
const ANSWERED = "return Number(alert('saved') === undefined) + Number(confirm('replace?')) * 2 + Number(prompt('name', 'untitled') === null) * 4;";

// --- [MODELS] --------------------------------------------------------------------------

const Bound = Schema.Struct({ port: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = Peer.listen(UxpPeer.Rpcs.merge(Evaluation.Rpcs.merge(InterfaceDescription.Rpcs).middleware(Dialogs)), { path: UxpPeer.path, origin: ORIGIN, peer: UxpPeer, key: UxpPeer.key }).pipe(Effect.provide(RpcSerialization.layerJson));
const firstClient = (links: Effect.Success<typeof linked>) => links.peers.pipe(Effect.flatMap(flow(Array.head, Effect.fromOption)), Effect.map(Struct.get('client')));
const dialed = Effect.fnUntraced(function* (dialogs: (host: { level: string }) => Effect.Effect<unknown, HostError, Scope.Scope>, ended: Stream.Stream<never, HostError>) {
    const [ready, host, seen, subscribed] = [yield* Deferred.make<Effect.Success<typeof linked>>(), { level: 'interactive' }, MutableRef.make<readonly string[]>([]), yield* Deferred.make<void>()];
    const routes = Layer.effectDiscard(Effect.flatMap(linked, (listened) => Deferred.succeed(ready, listened)));
    const services = yield* Layer.build(Layer.provideMerge(HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }), served(createServer, { port: 0 })));
    const [{ port }, links] = yield* Effect.all([Schema.decodeUnknownEffect(Bound)(Context.get(services, HttpServer.HttpServer).address), Deferred.await(ready)]);
    const observed = Effect.sync(() => {
        MutableRef.update(seen, Array.append(host.level));
        return host.level;
    });
    const sockets = Layer.effect(Socket.WebSocketConstructor)(Effect.map(Socket.WebSocketConstructor, (make) => (url: string) => make(Url.setHost(new URL(url), `127.0.0.1:${port}`).href, { headers: { origin: ORIGIN } }))).pipe(Layer.provide(layerWebSocketConstructor));
    const described = InterfaceDescription.serve(InterfaceDescription.fromToolbar({ current: Effect.map(observed, (id) => ({ id, label: id })), select: () => Effect.void, changes: Stream.never }));
    const link = UxpPlugin.dial({
        application: Effect.succeed('Suite Host'),
        group: Evaluation.Rpcs.merge(InterfaceDescription.Rpcs),
        handlers: Layer.merge(Evaluation.Rpcs.toLayer({ evaluate: () => Effect.map(observed, (level) => ({ result: Option.some(level) })) }), described.handlers),
        events: Stream.merge(described.pointer, Stream.merge(Stream.unwrap(Effect.as(Deferred.succeed(subscribed, undefined), Stream.never)), ended)),
        dialogs: dialogs(host),
    });
    yield* Layer.build(link.pipe(Layer.provide(Layer.merge(Layer.succeed(UxpPlugin)({ id: 'app.rasm.suite', host: { app: 'ID' }, requiredPermissions: { network: { domains: ['https://example.com', 'ws://localhost:7490'] } } }), sockets))));
    yield* Stream.runHead(Stream.filter(links.changes, Array.isArrayNonEmpty)).pipe(Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError(`the suite plugin linked to no listener on port ${port} within 20 seconds`) }));
    return {
        links,
        host,
        seen: Effect.sync(() => MutableRef.get(seen)),
        subscribed: Deferred.await(subscribed).pipe(Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError('the events subscription reached no host events of the suite plugin within 20 seconds') })),
    };
});
const raising = (error: Error): never => {
    throw error;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock(import('adobe:uxp'), () => ({}));
vi.mock(import('adobe:fs'), () => ({}));

it.effect('names the body line an error was built on when the body read its stack before throwing', () =>
    Effect.map(Effect.flip(UxpHost.execute(new Containment({}, {}), "(function body() {\n    const first = 1;\n    const error = new Error('early ' + first);\n    void error.stack;\n    throw error;\n})")), (failed) => {
        assert.instanceOf(failed, HostError);
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'early 1']);
    }),
);

it.effect(
    'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
    Effect.fnUntraced(function* () {
        yield* Effect.sync(() => {
            vi.stubGlobal('require', (module: string) => (module === 'indesign' ? { app: { version: '21.2' } } : raising(new Error(`Cannot find module '${module}'`))));
        });
        const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.Never))]);
        assert.instanceOf(refused, HostError);
        assert.deepStrictEqual([loaded, refused.reason, refused.subject], [{ app: { version: '21.2' } }, { _tag: 'Refused' }, "require('photoshop')"]);
    }),
);

it.effect('streams the arguments of each host listener call and removes the listener it added once the stream ends', () =>
    Effect.gen(function* () {
        const added = new Set<(...args: readonly [number, string]) => void>();
        const heard = yield* Stream.runCollect(
            Stream.take(
                UxpHost.listen<readonly [number, string]>('suite updates', {
                    add: (listener) => {
                        added.add(listener);
                        listener(3, 'three');
                        listener(5, 'five');
                    },
                    remove: (listener) => added.delete(listener),
                }),
                2,
            ),
        );
        assert.deepStrictEqual(
            [heard, added.size],
            [
                [
                    [3, 'three'],
                    [5, 'five'],
                ],
                0,
            ],
        );
    }),
);

it.effect('answers alert with undefined, confirm with false, and prompt with null inside an evaluated body, reaching no host dialog', () =>
    Effect.sync(() => {
        Record.toEntries(DIALOGS).forEach(([name, raise]) => {
            vi.stubGlobal(name, raise);
        });
    }).pipe(
        Effect.andThen(UxpHost.execute(new Containment({}, {}), Evaluation.expression(ANSWERED, false))),
        Effect.map((result) => assert.deepStrictEqual(result, Option.some(5))),
    ),
);

it.live(
    'holds the host dialog suppression over each evaluate and describe it serves and restores the host level after each, the events subscription holding none',
    Effect.fnUntraced(function* () {
        const { links, host, seen, subscribed } = yield* dialed((held) => UxpHost.preserve(held, { level: 'suppressed' }), Stream.never);
        const client = yield* firstClient(links);
        const evaluated = yield* client.evaluate({ code: 'unused', label: 'Run probe' });
        const between = host.level;
        yield* client.describe({});
        yield* client.events().pipe(Stream.runDrain, Effect.forkScoped);
        yield* subscribed;
        assert.deepStrictEqual([evaluated, between, yield* seen, host.level, Array.map(yield* links.peers, Struct.get('requests'))], [{ result: Option.some('suppressed') }, 'interactive', ['suppressed', 'suppressed', 'interactive'], 'interactive', [new Set(['events', 'evaluate', 'describe', 'operate'])]]);
    }, Effect.scoped),
);

it.live(
    'fails evaluate and describe with the HostError of a refused dialog suppression, decoded by the listening side, and runs no handler',
    Effect.fnUntraced(function* () {
        const refusal = HostError.refused('preferences level')();
        const { links, seen } = yield* dialed(() => refusal, Stream.never);
        const client = yield* firstClient(links);
        const [evaluated, described] = yield* Effect.all([Effect.flip(client.evaluate({ code: 'unused', label: 'Run probe' })), Effect.flip(client.describe({}))]);
        assert.instanceOf(evaluated, HostError);
        assert.deepStrictEqual([evaluated.message, described.message, yield* seen], [refusal.message, refusal.message, []]);
    }, Effect.scoped),
);

it.live(
    'fails the events subscription with the failure of the host event stream, the listening side reading its message',
    Effect.fnUntraced(function* () {
        const refusal = HostError.refused('theme updates')();
        const { links } = yield* dialed(() => Effect.void, Stream.fail(refusal));
        const client = yield* firstClient(links);
        const failed = yield* client.events().pipe(Stream.runDrain, Effect.flip, Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError('the events subscription ended with no failure within 20 seconds') }));
        assert.strictEqual(failed.message, refusal.message);
    }, Effect.scoped),
);
