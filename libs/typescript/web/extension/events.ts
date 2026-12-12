import { Effect, FiberSet, Queue, type Scope, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface EventSource<Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []> {
    readonly addListener: (callback: (...args: Args) => void, ...extra: Extra) => void;
    readonly removeListener: (callback: (...args: Args) => void) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const listen = <Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []>(event: EventSource<Args, Extra>, listener: (...args: Args) => void, ...extra: Extra): Effect.Effect<void, never, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.sync(() => event.addListener(listener, ...extra)),
        () => Effect.sync(() => event.removeListener(listener)),
    );

const ExtensionEvents = {
    listen,
    handle: Effect.fn('ExtensionEvents.handle')(function* <Args extends readonly unknown[], Extra extends readonly unknown[], E, R>(event: EventSource<Args, Extra>, handler: (...args: Args) => Effect.Effect<unknown, E, R>, ...extra: Extra) {
        const run = yield* FiberSet.makeRuntime<R, void, never>();
        yield* listen(
            event,
            (...args) => {
                run(Effect.ignoreCause(handler(...args), { log: 'Warn' }));
            },
            ...extra,
        );
    }),
    once: <Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []>(event: EventSource<Args, Extra>, ...extra: Extra): Effect.Effect<Args> =>
        Effect.callback<Args>((resume) => {
            const listener = (...args: Args): void => {
                event.removeListener(listener);
                resume(Effect.succeed(args));
            };
            event.addListener(listener, ...extra);
            return Effect.sync(() => event.removeListener(listener));
        }),
    stream: <Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []>(event: EventSource<Args, Extra> & EventSource<Args, readonly []>, { bufferSize, strategy, extra }: NonNullable<Parameters<typeof Stream.callback>[1]> & { readonly extra?: Extra } = {}): Stream.Stream<Args> =>
        Stream.callback<Args>(
            (queue) => {
                const listener = (...args: Args): void => {
                    Queue.offerUnsafe(queue, args);
                };
                return extra === undefined ? listen<Args>(event, listener) : listen<Args, Extra>(event, listener, ...extra);
            },
            { bufferSize, strategy },
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionEvents };
