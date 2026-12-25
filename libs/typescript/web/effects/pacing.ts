import { Array, Cause, Context, Duration, Effect, Function, Latch, MutableRef, Option, Predicate, Queue, Ref, Schema, Stream, SubscriptionRef } from 'effect';
import { HtmlMount, HtmlSubscription } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Pressure = Schema.Literals(['nominal', 'fair', 'serious', 'critical']);

const Host = Schema.Struct({ PressureObserver: Schema.declare((value): value is new (report: (records: readonly { readonly state: typeof Pressure.Type }[]) => void) => { readonly observe: (source: 'cpu') => Promise<void>; readonly disconnect: () => void } => Predicate.isFunction(value)) });

interface Tier {
    readonly rate: number;
    readonly scale: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const Tiers = Context.Reference<Readonly<Record<typeof Pressure.Type, Tier>>>('@rasm/web-effects/pacing/Tiers', { defaultValue: () => ({ nominal: { rate: Number.POSITIVE_INFINITY, scale: 1 }, fair: { rate: 60, scale: 0.75 }, serious: { rate: 30, scale: 0.5 }, critical: { rate: 0, scale: 0.5 } }) });

const pressure = Stream.callback<typeof Pressure.Type>((queue) =>
    Effect.gen(function* () {
        const { PressureObserver } = yield* Schema.decodeUnknownEffect(Host)(globalThis);
        const observer = yield* Effect.acquireRelease(
            Effect.sync(
                () =>
                    new PressureObserver((records) => {
                        Queue.offerAllUnsafe(
                            queue,
                            records.map(({ state }) => state),
                        );
                    }),
            ),
            (activeObserver) => Effect.sync(() => activeObserver.disconnect()),
        );
        yield* Effect.tryPromise({ try: () => observer.observe('cpu'), catch: (error) => new Cause.UnknownError(error) });
    }).pipe(Effect.ignore),
).pipe(Stream.prepend(['nominal' as const]), Stream.changes);

const ratios = Effect.map(HtmlSubscription.MediaQueries, ({ listen }) => {
    const moved = Effect.callback<void>((resume) => {
        const stop = listen(`(resolution: ${devicePixelRatio}dppx)`, () => {
            stop();
            resume(Effect.void);
        });
        return Effect.sync(stop);
    });
    return Stream.fromEffectRepeat(moved).pipe(
        Stream.prepend([undefined]),
        Stream.map(() => devicePixelRatio),
        Stream.changes,
    );
}).pipe(Stream.unwrap);

const Pacing = {
    Tiers,

    playWhileVisible: Effect.fnUntraced(function* <Scene extends { readonly margin: string }, A, E, R>(
        element: Element,
        scenes: Stream.Stream<Scene>,
        play: (scene: Scene, box: { readonly width: number; readonly height: number; readonly ratio: number }, tier: Tier & { readonly slow: Effect.Effect<void> }) => Stream.Stream<A, E, R>,
    ) {
        const tiers = yield* Tiers;
        const own = yield* SubscriptionRef.make({ level: 0, falls: 0 });
        const slow = SubscriptionRef.update(own, ({ level, falls }) => ({ level: Math.min(level + 1, Pressure.literals.length - 1), falls: falls + 1 }));
        const measured = SubscriptionRef.changes(own).pipe(
            Stream.switchMap(({ level, falls }) => {
                const rises = Effect.delay(SubscriptionRef.set(own, { level: level - 1, falls }), Duration.seconds(2 ** falls));
                return Stream.prepend(level > 0 ? Stream.fromEffectDrain(rises) : Stream.empty, [level]);
            }),
        );
        const currentTier = Stream.zipLatestWith(pressure, measured, (state, level) => tiers[Pressure.literals[Math.max(Pressure.literals.indexOf(state), level)] ?? 'critical']).pipe(Stream.changes);
        return Stream.zipLatestAll(
            scenes,
            HtmlMount.size(element),
            HtmlMount.onScreen(
                element,
                {},
                Stream.map(scenes, ({ margin }) => ({ rootMargin: margin })),
            ),
            currentTier,
            ratios,
        ).pipe(Stream.switchMap(([scene, box, isVisible, tier, ratio]) => (isVisible && box.width > 0 && box.height > 0 ? play(scene, { ...box, ratio }, { ...tier, slow }) : Stream.empty)));
    }, Stream.unwrap),

    styleChanges: (element: Element) => {
        const transitions = Stream.merge(Stream.fromEventListener<TransitionEvent>(element, 'transitionrun'), Stream.fromEventListener<TransitionEvent>(element, 'transitionend')).pipe(Stream.filter(({ propertyName }) => propertyName.startsWith('--')));
        const animations = Stream.fromEventListener<AnimationEvent>(element.ownerDocument, 'animationstart', { capture: true }).pipe(Stream.filter(({ target }) => target instanceof Element && target.contains(element)));
        return Stream.merge(transitions, animations).pipe(Stream.map(Function.constVoid));
    },

    isAnimated: (element: Element): boolean => Array.unfold(element.parentElement, (next) => Option.map(Option.fromNullishOr(next), (ancestor) => [ancestor, ancestor.parentElement] as const)).some((ancestor) => ancestor.getAnimations().some(({ playState }) => playState === 'running')),

    videoFrames: (video: HTMLVideoElement) =>
        Stream.callback<number>(
            (queue) =>
                Effect.gen(function* () {
                    const request = MutableRef.make(0);
                    const listen = () => {
                        const next = video.requestVideoFrameCallback((time) => {
                            Queue.offerUnsafe(queue, time);
                            listen();
                        });
                        MutableRef.set(request, next);
                    };
                    yield* Effect.addFinalizer(() => Effect.sync(() => video.cancelVideoFrameCallback(MutableRef.get(request))));
                    listen();
                }),
            { bufferSize: 1, strategy: 'sliding' },
        ),

    frames: Effect.fnUntraced(function* <E, R, E2, R2>({ rate, slow }: { readonly rate: number; readonly slow: Effect.Effect<void> }, wakes: Stream.Stream<unknown, E, R>, draw: (time: number, delta: number) => Effect.Effect<{ readonly works: boolean; readonly behind: boolean }, E2, R2>) {
        const { listen } = yield* HtmlSubscription.AnimationFrames;
        const due = yield* Latch.make(true);
        const initialState = { lastFrameTime: Option.none<number>(), lastDrawTime: Option.none<number>(), pace: Number.POSITIVE_INFINITY };
        const pacingState = yield* Ref.make(initialState);
        const late = yield* Ref.make(0);
        const frame = Effect.callback<number>((resume) => {
            const stop = listen((time) => {
                stop();
                resume(Effect.succeed(time));
            });
            return Effect.sync(stop);
        });
        const drawFrame = Effect.fnUntraced(function* (time: number, gap: number, pace: number) {
            yield* due.close;
            const delta = rate > 0 && Number.isFinite(gap) ? Math.min(gap, 2 * pace) / 1000 : 0;
            const [spent, { works, behind }] = yield* Effect.timed(draw(time, delta));
            const missed = Number(behind || Duration.toSeconds(spent) * 2 > delta);
            const share = yield* Ref.updateAndGet(late, (before) => before + (missed - before) * Math.min(delta, 1));
            yield* share > 0.5 ? Effect.andThen(Ref.set(late, 0), slow) : Effect.void;
            const goes = works && rate > 0;
            yield* Ref.set(pacingState, goes ? { lastFrameTime: Option.some(time), lastDrawTime: Option.some(time), pace: gap } : initialState);
            yield* goes ? due.open : Effect.void;
        });
        const tick = Effect.gen(function* () {
            yield* due.await;
            const time = yield* frame;
            const before = yield* Ref.get(pacingState);
            const since = Option.match({ onNone: () => Number.POSITIVE_INFINITY, onSome: (earlier: number) => time - earlier });
            const gap = since(before.lastDrawTime);
            yield* gap + since(before.lastFrameTime) / 2 < 1000 / rate ? Ref.set(pacingState, { ...before, lastFrameTime: Option.some(time) }) : drawFrame(time, gap, before.pace);
        });
        return yield* Effect.raceFirst(
            Effect.andThen(
                Stream.runForEach(wakes, () => due.open),
                Effect.never,
            ),
            Effect.forever(tick),
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pacing };
