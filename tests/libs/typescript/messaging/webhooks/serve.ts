import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { Context, Effect, Layer } from 'effect';
import { HttpRouter, HttpServer } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const serve = <E, R>(routes: Layer.Layer<never, E, R | HttpRouter.HttpRouter>) =>
    HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(
        Layer.provideMerge(layerTest),
        Layer.build,
        Effect.map((services) => new URL(HttpServer.formatAddress(Context.get(services, HttpServer.HttpServer).address))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
