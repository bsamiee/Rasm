import { Array, Cause, Context, Duration, Effect, Function, Latch, Option, Predicate, Queue, Schema, Stream, SubscriptionRef } from 'effect';
import { HtmlMount, HtmlSubscription } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

interface Tier {
    readonly rate: number;
    readonly scale: number;
}

const Pressure = Schema.Literals(['nominal', 'fair', 'serious', 'critical']);
const Host = Schema.Struct({ PressureObserver: Schema.declare((value): value is new (report: (records: readonly { readonly state: typeof Pressure.Type }[]) => void) => { readonly observe: (source: 'cpu') => Promise<void>; readonly disconnect: () => void } => Predicate.isFunction(value)) });

// --- [VALUES] --------------------------------------------------------------------------

const Tiers = Context.Reference<Readonly<Record<typeof Pressure.Type, Tier>>>('@rasm/web-effects/pacing/Tiers', { defaultValue: () => ({ nominal: { rate: Number.POSITIVE_INFINITY, scale: 1 }, fair: { rate: 60, scale: 0.75 }, serious: { rate: 30, scale: 0.5 }, critical: { rate: 0, scale: 0.5 } }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const listenOnce = <A>(listen: (report: (value: A) => void) => () => void) =>
    Effect.callback<A>((resume) => {
        const detach = Effect.sync(() => stop());
        const stop = listen((value) => resume(Effect.as(detach, value)));
        return detach;
    });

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
    const moved = listenOnce<number>((report) => listen(`(resolution: ${devicePixelRatio}dppx)`, () => report(devicePixelRatio)));
    return Stream.fromEffectRepeat(moved).pipe(Stream.prepend([devicePixelRatio]), Stream.changes);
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

    timestamps: (interval: number) => Effect.map(HtmlSubscription.AnimationFrames, ({ now, listen }) => Stream.fromEffectRepeat(listenOnce<number>(listen)).pipe(Stream.mapAccum(now, (last, time) => (time - last < interval ? [last, []] : [time, [time]])))).pipe(Stream.unwrap),

    videoFrames: (video: HTMLVideoElement) =>
        Stream.fromEffectRepeat(
            listenOnce<number>((report) => {
                const request = video.requestVideoFrameCallback(report);
                return () => video.cancelVideoFrameCallback(request);
            }),
        ).pipe(Stream.buffer({ capacity: 1, strategy: 'sliding' })),

    frames: Effect.fnUntraced(function* <E, R, E2, R2>({ rate, slow }: { readonly rate: number; readonly slow: Effect.Effect<void> }, wakes: Stream.Stream<unknown, E, R>, draw: (time: number, delta: number) => Effect.Effect<{ readonly works: boolean; readonly behind: boolean }, E2, R2>) {
        const { listen } = yield* HtmlSubscription.AnimationFrames;
        const due = yield* Latch.make(true);
        const idle = { lastFrameTime: Option.none<number>(), lastDrawTime: Option.none<number>(), pace: Number.POSITIVE_INFINITY };
        const initial = { ...idle, late: 0 };
        const drawFrame = Effect.fnUntraced(function* (time: number, gap: number, { pace, late }: typeof initial) {
            yield* due.close;
            const delta = rate > 0 && Number.isFinite(gap) ? Math.min(gap, 2 * pace) / 1000 : 0;
            const [spent, { works, behind }] = yield* Effect.timed(draw(time, delta));
            const missed = Number(behind || Duration.toSeconds(spent) * 2 > delta);
            const share = late + (missed - late) * Math.min(delta, 1);
            const overloaded = share > 0.5;
            yield* overloaded ? slow : Effect.void;
            const goes = works && rate > 0;
            yield* goes ? due.open : Effect.void;
            return { ...(goes ? { lastFrameTime: Option.some(time), lastDrawTime: Option.some(time), pace: gap } : idle), late: overloaded ? 0 : share };
        });
        const playback = Stream.fromEffectRepeat(Effect.andThen(due.await, listenOnce<number>(listen))).pipe(
            Stream.runFoldEffect(
                () => initial,
                (before, time) => {
                    const since = Option.match({ onNone: () => Number.POSITIVE_INFINITY, onSome: (earlier: number) => time - earlier });
                    const gap = since(before.lastDrawTime);
                    return gap + since(before.lastFrameTime) / 2 < 1000 / rate ? Effect.succeed({ ...before, lastFrameTime: Option.some(time) }) : drawFrame(time, gap, before);
                },
            ),
            Effect.andThen(Effect.never),
        );
        return yield* wakes.pipe(
            Stream.runForEach(() => due.open),
            Effect.andThen(Effect.never),
            Effect.raceFirst(playback),
        );
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pacing };
