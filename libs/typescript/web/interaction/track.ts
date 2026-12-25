import { type Duration, Effect, FiberHandle, MutableRef, Queue, Stream, Struct, UndefinedOr } from 'effect';
import { Renderer } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

interface Step<State, Out> {
    readonly state: State;
    readonly emit?: readonly Out[];
    readonly take?: boolean;
    readonly after?: Duration.Input | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const track = <Args, State, Out>(
    {
        initial,
        listeners,
        elapsed,
        flushed,
        draw,
    }: {
        readonly initial: State;
        readonly listeners: readonly (readonly [
            target: { readonly addEventListener: <K extends keyof HTMLElementEventMap>(type: K, listener: (event: HTMLElementEventMap[K]) => void, options: AddEventListenerOptions) => void },
            steps: { readonly [K in keyof HTMLElementEventMap]?: (state: State, event: HTMLElementEventMap[K], args: Args) => Step<State, Out> | undefined },
            options?: AddEventListenerOptions,
        ])[];
        readonly elapsed?: (state: State, args: Args) => Step<State, Out> | undefined;
        readonly flushed?: (state: State, args: Args) => Step<State, Out> | undefined;
        readonly draw?: (state: State, before: State, args: Args) => void;
    },
    args: Args,
    changes: Stream.Stream<Args> = Stream.succeed(args),
): Stream.Stream<Out> =>
    Stream.callback<Out>((queue) =>
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            const schedule = yield* FiberHandle.makeRuntime<never>();
            const flushes = yield* Queue.sliding<undefined>(1);
            const held = MutableRef.make<{ readonly state: State; readonly args: Args }>({ state: initial, args });
            const settle = (next: { readonly state?: State; readonly args?: Args } = {}): void => {
                const last = MutableRef.get(held);
                const now = MutableRef.setAndGet(held, { ...last, ...next });
                draw?.(now.state, last.state, now.args);
            };
            const take = (step: typeof elapsed): void => {
                const now = MutableRef.get(held);
                UndefinedOr.map(signal.aborted ? undefined : step?.(now.state, now.args), apply);
            };
            const apply = ({ state, emit = [], after }: Step<State, Out>): void => {
                settle({ state });
                Queue.offerAllUnsafe(queue, emit);
                UndefinedOr.map(after, (wait) => schedule(Effect.sync(() => take(elapsed)).pipe(Effect.delay(wait))));
            };
            const rest = (next?: Args): void => {
                settle(next === undefined ? {} : { args: next });
                Queue.offerUnsafe(flushes, undefined);
            };
            listeners.forEach(([target, steps, options]) => {
                const inside = target instanceof Element && options?.capture === true ? target : undefined;
                const attach = <K extends keyof HTMLElementEventMap>(type: K) =>
                    (inside?.ownerDocument ?? target).addEventListener(
                        type,
                        (event) => {
                            const now = MutableRef.get(held);
                            UndefinedOr.map(inside === undefined || event.composedPath().includes(inside) ? steps[type]?.(now.state, event, now.args) : undefined, (step) => {
                                const taken = step.take === true ? event : undefined;
                                taken?.preventDefault();
                                taken?.stopImmediatePropagation();
                                apply(step);
                            });
                        },
                        { ...options, signal },
                    );
                Struct.keys(steps).forEach(attach);
            });
            yield* Effect.addFinalizer(() => Effect.sync(() => settle({ state: initial })));
            yield* Renderer.onFlush({ after: () => rest() });
            yield* Stream.fromQueue(flushes).pipe(
                Stream.runForEach(() => Effect.sync(() => take(flushed))),
                Effect.forkScoped,
            );
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => rest(next))),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { track };
