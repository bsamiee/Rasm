import { Effect, type Layer } from 'effect';
import { HttpRouter } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const webHandler = <A, E, R extends Layer.Services<Parameters<typeof HttpRouter.toWebHandler>[0]>>(routes: Layer.Layer<A, E, R>) =>
    Effect.acquireRelease(
        Effect.sync(() => HttpRouter.toWebHandler(routes, { disableLogger: true })),
        ({ dispose }) => Effect.promise(dispose),
    ).pipe(Effect.map(({ handler }) => handler));

// --- [EXPORTS] -------------------------------------------------------------------------

export { webHandler };
