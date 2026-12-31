import { once } from 'node:events';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { Context, Deferred, Effect, Layer, Queue, Schema } from 'effect';
import { HttpClient, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { RpcSerialization } from 'effect/rpc';

// --- [VALUES] --------------------------------------------------------------------------

const path = '/peers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const TestPeer = {
    path,

    silences: [
        { pingInterval: undefined, first: 'Request' },
        { pingInterval: 'Infinity', first: 'Request' },
        { pingInterval: '1 second', first: 'Ping' },
    ],

    link: (strategy?: ConstructorParameters<typeof TransformStream<Uint8Array, Uint8Array>>[1]) => {
        const sent = new TransformStream<Uint8Array, Uint8Array>(undefined, strategy);
        const received = new TransformStream<Uint8Array, Uint8Array>();
        return { near: { readable: received.readable, writable: sent.writable }, far: { readable: sent.readable, writable: received.writable } };
    },

    listen: Effect.fnUntraced(function* <A, R>(listen: Effect.Effect<A, never, R>, serialization = RpcSerialization.layerJson) {
        const listening = yield* Deferred.make<A>();
        const routes = Layer.effectDiscard(Effect.flatMap(listen, (listener) => Deferred.succeed(listening, listener))).pipe(Layer.provide(serialization));
        const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build);
        const { address } = Context.get(services, HttpServer.HttpServer);
        return { http: Context.get(services, HttpClient.HttpClient), listener: yield* Deferred.await(listening), url: new URL(path, NetAddress.formatUrlUnsafe(address, 'ws')) };
    }),

    open: Effect.fnUntraced(function* (url: URL | string) {
        const [received, closes] = yield* Effect.all([Queue.unbounded<unknown>(), Queue.unbounded<number>()]);
        const socket = yield* Effect.acquireRelease(
            Effect.sync(() => new WebSocket(url)),
            (opened) => Effect.sync(() => opened.close()),
        );
        socket.addEventListener('message', ({ data }) => {
            Queue.offerUnsafe(received, data);
        });
        socket.addEventListener('close', ({ code }) => {
            Queue.offerUnsafe(closes, code);
        });
        yield* Effect.promise((signal) => once(socket, 'open', { signal }));
        return { socket: { send: socket.send.bind(socket) }, received, closes, message: Effect.flatMap(Queue.take(received), readJson) };
    }),

    readJson,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TestPeer };
