import { makeUpgradeHandler } from '@effect/platform-node/NodeHttpServer';
import { type ServerOptions, WebSocketServer } from '@effect/platform-node/NodeWS';
import { Effect, Scope } from 'effect';
import type { HttpMiddleware, HttpServerResponse } from 'effect/http';

// --- [COMPOSITION] ---------------------------------------------------------------------

const NodeTransport = {
    makeUpgradeHandler: Effect.fnUntraced(function* <R, E, App extends Effect.Effect<HttpServerResponse.HttpServerResponse, unknown, unknown> = Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>>(
        httpEffect: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>,
        {
            scope,
            websocket,
            ...options
        }: {
            readonly scope: Scope.Scope;
            readonly middleware?: HttpMiddleware.HttpMiddleware.Applied<App, E, R> | undefined;
            readonly highWaterMark?: number | undefined;
            readonly websocket?: Omit<ServerOptions, 'noServer' | 'server' | 'host' | 'port' | 'path'> | undefined;
        },
    ) {
        const wss = yield* Effect.acquireRelease(
            Effect.sync(() => new WebSocketServer({ ...websocket, noServer: true })),
            (server) =>
                Effect.callback<void>((resume) => {
                    server.close(() => resume(Effect.void));
                }),
        ).pipe(Scope.provide(scope), Effect.cached);
        return yield* makeUpgradeHandler(wss, httpEffect, { scope, ...options });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeTransport };
