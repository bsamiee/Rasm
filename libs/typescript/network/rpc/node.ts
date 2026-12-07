import { makeUpgradeHandler } from '@effect/platform-node/NodeHttpServer';
import { layerTls, makeTls } from '@effect/platform-node/NodeSocket';
import * as NodeSocketServer from '@effect/platform-node/NodeSocketServer';
import { layerWebSocketConstructor, type ServerOptions, WebSocketServer } from '@effect/platform-node/NodeWS';
import { Effect, Layer, Scope } from 'effect';
import type { HttpMiddleware, HttpServerResponse } from 'effect/http';
import type { Rpc, RpcGroup } from 'effect/rpc';
import { Socket, SocketServer } from 'effect/socket';
import { Duplex } from '#/duplex';
import type { Endpoint } from '#/endpoint';
import { Peer } from '#/peer';

// --- [TYPES] ---------------------------------------------------------------------------

type TlsClientOptions = Parameters<typeof layerTls>[0];
type TlsServerOptions = Parameters<typeof NodeSocketServer.layerTls>[0];
type WebSocketServerOptions = Omit<ServerOptions, 'noServer' | 'server' | 'host' | 'port' | 'path'>;

interface UpgradeHandlerOptions<R, E, App extends Effect.Effect<HttpServerResponse.HttpServerResponse, unknown, unknown>> {
    readonly scope: Scope.Scope;
    readonly middleware?: HttpMiddleware.HttpMiddleware.Applied<App, E, R> | undefined;
    readonly highWaterMark?: number | undefined;
    readonly websocket?: WebSocketServerOptions | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeWebSocketServer = (wss: WebSocketServer): Effect.Effect<void> =>
    Effect.callback<void>((resume) => {
        wss.close(() => resume(Effect.void));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const serveTls = <Rpcs extends Rpc.Any>(endpoint: Endpoint<Rpcs>, tlsOptions: TlsServerOptions, serverOptions?: Parameters<Endpoint<Rpcs>['serveSocket']>[0]) => endpoint.serveSocket(serverOptions).pipe(Layer.provide(NodeSocketServer.layerTls(tlsOptions)));

const clientTls = <Rpcs extends Rpc.Any>(endpoint: Endpoint<Rpcs>, tlsOptions: TlsClientOptions, clientOptions?: Parameters<Endpoint<Rpcs>['clientSocket']>[0]) => endpoint.clientSocket(clientOptions).pipe(Effect.provideServiceEffect(Socket.Socket, makeTls(tlsOptions)));

const dialDuplexTls = <Local extends Rpc.Any, Remote extends Rpc.Any, const Flatten extends boolean = false>(tlsOptions: TlsClientOptions, options: Parameters<typeof Duplex.dial<Local, Remote, Flatten>>[0]) => Duplex.dial(options).pipe(Effect.provideServiceEffect(Socket.Socket, makeTls(tlsOptions)));

const listenDuplexTls = <Local extends Rpc.Any, Remote extends Rpc.Any, E = never, R = never, const Flatten extends boolean = false>(tlsOptions: TlsServerOptions, options: Parameters<typeof Duplex.listen<Local, Remote, E, R, Flatten>>[0]) =>
    Duplex.listen(options).pipe(Effect.provideServiceEffect(SocketServer.SocketServer, NodeSocketServer.makeTls(tlsOptions)));

const dialPeer = <Rpcs extends Rpc.Any, E = never, R = never>(group: RpcGroup.RpcGroup<Rpcs>, options: Parameters<typeof Peer.dial<Rpcs, E, R>>[1]) => Peer.dial(group, options).pipe(Layer.provide(layerWebSocketConstructor));

const NodeTransport = {
    layerTlsSocket: layerTls,
    layerTlsServer: NodeSocketServer.layerTls,
    layerWebSocketConstructor,
    serveTls,
    clientTls,
    dialDuplexTls,
    listenDuplexTls,
    dialPeer,
    makeUpgradeHandler: Effect.fnUntraced(function* <R, E, App extends Effect.Effect<HttpServerResponse.HttpServerResponse, unknown, unknown> = Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>>(httpEffect: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>, options: UpgradeHandlerOptions<R, E, App>) {
        const lazyWss = yield* Effect.cached(Effect.sync(() => new WebSocketServer({ ...options.websocket, noServer: true })).pipe(Effect.tap((wss) => Scope.addFinalizer(options.scope, closeWebSocketServer(wss)))));
        return yield* makeUpgradeHandler(lazyWss, httpEffect, {
            scope: options.scope,
            middleware: options.middleware,
            highWaterMark: options.highWaterMark,
        });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTransport };
