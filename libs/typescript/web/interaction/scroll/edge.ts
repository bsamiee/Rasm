import { Array, Effect, FiberHandle, Function, MutableRef, Number, Option, Queue, Schema, Stream, UndefinedOr } from 'effect';
import { HtmlSubscription } from 'effect/ui/html';
import { ancestors } from '#/ancestors';
import { scrollContainers } from '#/scroll/containers';

// --- [VALUES] --------------------------------------------------------------------------

const axes = { x: { start: 'left', end: 'right', crossAxis: 'y', offset: 'scrollLeft' }, y: { start: 'top', end: 'bottom', crossAxis: 'x', offset: 'scrollTop' } } as const;

const still = { x: Option.none<Pull>(), y: Option.none<Pull>() };

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ edge: Schema.optionalKey(Schema.Finite), speed: Schema.optionalKey(Schema.Finite) });

interface Point {
    readonly x: number;
    readonly y: number;
}

interface DragState<A> {
    readonly event: A;
    readonly point: Point;
    readonly low: Point;
    readonly high: Point;
    readonly around: ReturnType<typeof scrollContainers>;
}

interface Pull {
    readonly element: Element;
    readonly owed: number;
    readonly reached: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const follow = <A>(last: DragState<A> | undefined, pulls: readonly Pull[], event: A, { x, y, over }: Point & { readonly over: Element }): DragState<A> => {
    const containers = scrollContainers(over);
    const { low, high, around } = last ?? { low: { x, y }, high: { x, y }, around: [] };
    const left = around.filter(({ element }) => containers.every((inner) => inner.element !== element));
    const isPast = left.length + containers.length === around.length && left.some(({ element }) => pulls.some((pull) => pull.element === element));
    return { event, point: { x, y }, low: { x: Number.min(low.x, x), y: Number.min(low.y, y) }, high: { x: Number.max(high.x, x), y: Number.max(high.y, y) }, around: isPast ? around : containers };
};

const pace = (axis: keyof typeof axes, { free, visible }: ReturnType<typeof scrollContainers>[number], { point, low, high }: Pick<DragState<unknown>, 'point' | 'low' | 'high'>, edge: number): number => {
    const { start, end, crossAxis } = axes[axis];
    const box = visible();
    const extent = box[end] - box[start];
    const depth = (edgeDistance: number, farthest: number) => {
        const band = Number.min(extent * edge, farthest);
        const isBeside = Number.between(point[crossAxis], { minimum: box[axes[crossAxis].start] - band, maximum: box[axes[crossAxis].end] + band });
        return isBeside && band > 0 && edgeDistance < band ? (1 - Number.max(edgeDistance, 0) / band) ** 2 : 0;
    };
    return free[axis] ? extent * (depth(box[end] - point[axis], box[end] - low[axis]) - depth(point[axis] - box[start], high[axis] - box[start])) : 0;
};

const pull = <A>(axis: keyof typeof axes, hand: DragState<A>, last: Option.Option<Pull>, { edge, share, unsnap }: { readonly edge: number; readonly share: number; readonly unsnap: (element: Element) => void }): Option.Option<Pull> =>
    Array.findFirst(hand.around, (container) => {
        const { element } = container;
        const { start, offset } = axes[axis];
        const distance = pace(axis, container, hand, edge) * share;
        const direction = Math.sign(distance);
        const before = element[offset];
        const { owed, reached } = Option.getOrElse(
            Option.filter(last, (moving) => moving.element === element),
            () => ({ owed: direction, reached: before }),
        );
        const due = direction * Number.max(direction * (owed + distance) - Number.max(direction * (before - reached), 0), 0);
        const whole = Math.trunc(due);
        UndefinedOr.map(whole === 0 ? undefined : element, unsnap);
        element.scrollBy({ [start]: whole, behavior: 'instant' });
        return distance === 0 || (whole !== 0 && element[offset] === before) ? Option.none() : Option.some({ element, owed: due - whole, reached: element[offset] });
    });

const EdgeScroll = {
    Options,
    stream: <A>(node: Element, events: Stream.Stream<A>, pointOf: (event: A) => (Point & { readonly over: Element }) | undefined, options: () => typeof Options.Type = () => ({})): Stream.Stream<A> =>
        Stream.callback<A>(
            Effect.fnUntraced(function* (queue) {
                const { listen, now } = yield* HtmlSubscription.AnimationFrames;
                const drag = yield* FiberHandle.make<never>();
                const dragState = MutableRef.make<DragState<A> | undefined>(undefined);
                const pulls = MutableRef.make(still);
                const pulling = Effect.callback<never>((_, signal) => {
                    const clock = MutableRef.make(now());
                    const unsnapped = MutableRef.make<readonly Animation[]>([]);
                    const animateUnsnapped = Function.memoize((element: Element): Animation => {
                        const animation = element.animate({ scrollSnapType: 'none' }, { fill: 'forwards' });
                        MutableRef.update(unsnapped, Array.append(animation));
                        return animation;
                    });
                    const unsnap = (element: Element): void => {
                        animateUnsnapped(element);
                    };
                    const turn = (time: number): void => {
                        const { edge = 0.2, speed = 2 } = options();
                        const share = Number.min((speed * Number.max(time - MutableRef.getAndSet(clock, time), 0)) / 1000, 1);
                        UndefinedOr.map(MutableRef.get(dragState), (hand) => MutableRef.update(pulls, ({ x, y }) => ({ x: pull('x', hand, x, { edge, share, unsnap }), y: pull('y', hand, y, { edge, share, unsnap }) })));
                    };
                    const repeat = (): void => {
                        UndefinedOr.map(MutableRef.get(dragState), ({ event }) => Queue.offerUnsafe(queue, event));
                    };
                    new Set(ancestors(node).map((element) => element.getRootNode())).forEach((root) => root.addEventListener('scroll', repeat, { capture: true, passive: true, signal }));
                    const stop = listen(turn);
                    return Effect.sync(() => {
                        stop();
                        MutableRef.get(unsnapped).forEach((animation) => animation.cancel());
                        MutableRef.set(pulls, still);
                    });
                });
                const hear = (event: A) => {
                    const spot = pointOf(event);
                    const { x, y } = MutableRef.get(pulls);
                    MutableRef.update(dragState, (last) => spot && follow(last, Array.getSomes([x, y]), event, spot));
                    Queue.offerUnsafe(queue, event);
                    return spot === undefined ? FiberHandle.clear(drag) : Effect.asVoid(FiberHandle.run(drag, pulling, { onlyIfMissing: true }));
                };
                yield* Stream.runForEach(events, (event) => Effect.suspend(() => hear(event)));
                yield* Queue.end(queue);
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EdgeScroll };
