import { type Duration, Effect, FiberMap, MutableRef, Queue, Stream, Struct, UndefinedOr } from 'effect';
import { Renderer } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface HTMLElementEventMap {
        readonly visibilitychange: globalThis.Event;
    }
}

interface Step<State, Out> {
    readonly state: State;
    readonly emit?: readonly Out[];
    readonly consume?: boolean;
    readonly after?: Duration.Input | undefined;
    readonly act?: () => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const track = <Args, State, Out>(
    {
        initial,
        listeners,
        onElapsed,
        onFlush,
        draw,
        clear,
    }: {
        readonly initial: State;
        readonly listeners: readonly (readonly [
            target: { readonly addEventListener: <K extends keyof HTMLElementEventMap>(type: K, listener: (event: HTMLElementEventMap[K]) => void, options: AddEventListenerOptions) => void },
            steps: { readonly [K in keyof HTMLElementEventMap]?: (state: State, event: HTMLElementEventMap[K], args: Args) => Step<State, Out> | undefined },
            options?: AddEventListenerOptions,
        ])[];
        readonly onElapsed?: (state: State, args: Args) => Step<State, Out> | undefined;
        readonly onFlush?: (state: State, args: Args) => Step<State, Out> | undefined;
        readonly draw?: (state: State, before: State, args: Args) => void;
        readonly clear?: () => void;
    },
    args: Args,
    changes: Stream.Stream<Args> = Stream.succeed(args),
): Stream.Stream<Out> =>
    Stream.callback<Out>((queue) =>
        Effect.gen(function* () {
            const current = MutableRef.make<{ readonly state: State; readonly args: Args }>({ state: initial, args });
            const set = (next: { readonly state?: State; readonly args?: Args }): void => {
                const last = MutableRef.get(current);
                const now = MutableRef.setAndGet(current, { ...last, ...next });
                draw?.(now.state, last.state, now.args);
            };
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    set({ state: initial });
                    clear?.();
                }),
            );
            const defer = yield* FiberMap.makeRuntime<never, 'onElapsed' | 'onFlush'>();
            const signal = yield* Effect.abortSignal;
            const apply = ({ state, emit = [], after, act }: Step<State, Out>): void => {
                set({ state });
                Queue.offerAllUnsafe(queue, emit);
                UndefinedOr.map(after, (wait) => later('onElapsed', Effect.sleep(wait)));
                act?.();
            };
            const later = (moment: 'onElapsed' | 'onFlush', wait: Effect.Effect<void>) =>
                defer(
                    moment,
                    Effect.map(wait, () => {
                        const now = MutableRef.get(current);
                        UndefinedOr.map({ onElapsed, onFlush }[moment]?.(now.state, now.args), apply);
                    }),
                );
            const refresh = (next: { readonly args?: Args }): void => {
                set(next);
                later('onFlush', Effect.yieldNow);
            };
            listeners.forEach(([target, steps, options]) => {
                const inside = target instanceof Element && options?.capture === true ? target : undefined;
                const root = inside?.getRootNode();
                const source = root instanceof ShadowRoot ? root : (inside?.ownerDocument ?? target);
                const attach = <K extends keyof HTMLElementEventMap>(type: K) =>
                    source.addEventListener(
                        type,
                        (event) => {
                            const now = MutableRef.get(current);
                            UndefinedOr.map(inside === undefined || event.composedPath().includes(inside) ? steps[type]?.(now.state, event, now.args) : undefined, (step) => {
                                const consumed = step.consume === true ? event : undefined;
                                consumed?.preventDefault();
                                consumed?.stopImmediatePropagation();
                                apply(step);
                            });
                        },
                        { ...options, signal },
                    );
                Struct.keys(steps).forEach(attach);
            });
            yield* Renderer.onFlush({ after: () => refresh({}) });
            refresh({});
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => refresh({ args: next }))),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { track };
