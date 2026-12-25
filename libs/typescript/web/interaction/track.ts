import { type Duration, Effect, FiberMap, Function, MutableRef, Queue, Scheduler, Stream, Struct, UndefinedOr } from 'effect';
import { Renderer } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const pointerEvents = ['pointercancel', 'pointerdown', 'pointerenter', 'pointerleave', 'pointermove', 'pointerout', 'pointerover', 'pointerup'] as const;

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

interface Tracking<Args, State, Out> {
    readonly initial: State;
    readonly listeners: readonly (readonly [
        target: { readonly addEventListener: <K extends keyof HTMLElementEventMap>(type: K, listener: (event: HTMLElementEventMap[K]) => void, options: AddEventListenerOptions) => void },
        steps: { readonly [K in keyof HTMLElementEventMap]?: (state: State, event: HTMLElementEventMap[K], args: Args) => Step<State, Out> | undefined },
        options?: AddEventListenerOptions,
    ])[];
    readonly onElapsed?: (state: State, args: Args) => Step<State, Out> | undefined;
    readonly onFlush?: (state: State, args: Args) => Step<State, Out> | undefined;
    readonly onTaken?: (state: State, out: Out) => State;
    readonly onAnswer?: (state: State, args: Args) => Step<State, Out> | undefined;
    readonly draw?: (state: State, before: State, args: Args) => void;
    readonly clear?: () => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const microtask = Effect.promise(() => Promise.resolve());

const reports = <Args, State, Out>({ initial, listeners, onElapsed, onFlush, onTaken, onAnswer, draw, clear }: Tracking<Args, State, Out>, args: Args, changes: Stream.Stream<Args> = Stream.succeed(args)): Stream.Stream<() => Out> =>
    Stream.callback<() => Out>((queue) =>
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
            const defer = yield* FiberMap.makeRuntime<never, 'onElapsed' | 'onFlush' | 'onAnswer'>();
            const signal = yield* Effect.abortSignal;
            const apply = ({ state, emit = [], after, act }: Step<State, Out>): void => {
                set({ state });
                Queue.offerAllUnsafe(
                    queue,
                    emit.map((out) => () => {
                        UndefinedOr.map(onTaken, (step) => set({ state: step(MutableRef.get(current).state, out) }));
                        UndefinedOr.map(onAnswer, () => later('onAnswer', Effect.andThen(microtask, microtask)));
                        return out;
                    }),
                );
                UndefinedOr.map(after, (wait) => later('onElapsed', Effect.sleep(wait)));
                act?.();
            };
            const run = (moment: 'onElapsed' | 'onFlush' | 'onAnswer'): void => {
                const now = MutableRef.get(current);
                UndefinedOr.map({ onElapsed, onFlush, onAnswer }[moment]?.(now.state, now.args), apply);
            };
            const later = (moment: Parameters<typeof run>[0], wait: Effect.Effect<void>) =>
                defer(
                    moment,
                    Effect.map(wait, () => run(moment)),
                );
            const refresh = (next: { readonly args?: Args }): void => {
                set(next);
                UndefinedOr.map(next.args, () => run('onAnswer'));
                UndefinedOr.map(onFlush, () => later('onFlush', Effect.yieldNow));
            };
            listeners.forEach(([target, steps, options]) => {
                const inside = target instanceof Element && options?.capture === true ? target : undefined;
                const root = inside?.getRootNode();
                const source = root instanceof ShadowRoot ? root : (inside?.ownerDocument ?? target);
                (source instanceof Document ? pointerEvents : []).forEach((type) => source.addEventListener(type, Function.constVoid, { passive: false }));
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
                Effect.provideService(Scheduler.PreventSchedulerYield, onAnswer !== undefined),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    );

const track = Object.assign(<Args, State, Out>(tracking: Tracking<Args, State, Out>, args: Args, changes?: Stream.Stream<Args>): Stream.Stream<Out> => Stream.map(reports(tracking, args, changes), (report) => report()), { reports });

// --- [EXPORTS] -------------------------------------------------------------------------

export { track };
