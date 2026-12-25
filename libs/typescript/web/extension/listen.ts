import { Effect, FiberSet } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const listen = Effect.fn('listen')(function* <Args extends readonly unknown[], Filter extends readonly unknown[], E, R>(
    event: { readonly addListener: (listener: (...args: Args) => void, ...filter: Filter) => void; readonly removeListener: (listener: (...args: Args) => void) => void },
    handler: (...args: Args) => Effect.Effect<unknown, E, R>,
    ...filter: Filter
) {
    const run = yield* FiberSet.makeRuntime<R, void, never>();
    const listener = (...args: Args): void => {
        run(Effect.ignoreCause(handler(...args), { log: 'Warn' }));
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => event.addListener(listener, ...filter)),
        () => Effect.sync(() => event.removeListener(listener)),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { listen };
