import { Cause, Context, Effect, Predicate, Queue, Schema, Stream } from 'effect';
import { HtmlMount, HtmlSubscription } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Pressure = Schema.Literals(['nominal', 'fair', 'serious', 'critical']);

const Host = Schema.Struct({
    PressureObserver: Schema.declare((value): value is new (report: (records: readonly { readonly state: typeof Pressure.Type }[]) => void) => { readonly observe: (source: 'cpu', options: { readonly sampleInterval: number }) => Promise<void>; readonly disconnect: () => void } => Predicate.isFunction(value)),
});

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
            (held) => Effect.sync(() => held.disconnect()),
        );
        yield* Effect.tryPromise({ try: () => observer.observe('cpu', { sampleInterval: 2000 }), catch: (error) => new Cause.UnknownError(error) });
    }).pipe(Effect.ignore),
).pipe(Stream.prepend(['nominal' as const]), Stream.changes);

const Pacing = {
    Tiers,

    whileSeen: <Scene extends { readonly margin: string }, A, E, R>(element: Element, scenes: Stream.Stream<Scene>, play: (scene: Scene, box: { readonly width: number; readonly height: number }, tier: Tier) => Stream.Stream<A, E, R>) =>
        Effect.map(Tiers, (tiers) =>
            Stream.zipLatestAll(
                scenes,
                HtmlMount.size(element),
                HtmlMount.onScreen(
                    element,
                    {},
                    Stream.map(scenes, ({ margin }) => ({ rootMargin: margin })),
                ),
                Stream.map(pressure, (state) => tiers[state]),
            ).pipe(Stream.switchMap(([scene, box, seen, tier]) => (seen && box.width > 0 && box.height > 0 ? play(scene, box, tier) : Stream.empty))),
        ).pipe(Stream.unwrap),

    restyled: (element: Element) => Stream.fromEventListener<TransitionEvent>(element, 'transitionend').pipe(Stream.filter(({ propertyName }) => propertyName.startsWith('--'))),

    rate: (element: Element, rate: number): number => (getComputedStyle(element).getPropertyValue('--motion-ambient').trim() === 'paused' ? 0 : rate),

    frames: Effect.fnUntraced(function* (rate: number) {
        const { listen, now } = yield* HtmlSubscription.AnimationFrames;
        const ticks = Stream.callback<number>(
            (queue) =>
                Effect.acquireRelease(
                    Effect.sync(() =>
                        listen((time) => {
                            Queue.offerUnsafe(queue, time);
                        }),
                    ),
                    (stop) => Effect.sync(stop),
                ),
            { bufferSize: 1, strategy: 'sliding' },
        );
        return rate > 0 ? Stream.mapAccum(ticks, now, (last, time) => (time - last < 1000 / rate - 2 ? [last, []] : [time, [Math.min(time - last, 250) / 1000]])) : Stream.empty;
    }, Stream.unwrap),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pacing };
