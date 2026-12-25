import { Array, Effect, FiberHandle, MutableRef, Number, Option, Queue, Schema, Stream } from 'effect';
import { scrollers } from '#/scroll/scrollers';

// --- [VALUES] --------------------------------------------------------------------------

const axes = { x: { start: 'left', end: 'right', across: 'y' }, y: { start: 'top', end: 'bottom', across: 'x' } } as const;

const still = { x: 0, y: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ edge: Schema.optionalKey(Schema.Finite), speed: Schema.optionalKey(Schema.Finite) });

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Held<A> {
    readonly event: A;
    readonly point: Point;
    readonly low: Point;
    readonly high: Point;
    readonly around: ReturnType<typeof scrollers>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const both = (of: (axis: keyof typeof axes) => number): Point => ({ x: of('x'), y: of('y') });

const frame = Effect.callback<number>((resume) => {
    const handle = requestAnimationFrame((time) => resume(Effect.succeed(time)));
    return Effect.sync(() => cancelAnimationFrame(handle));
});

const roots = (node: Node) =>
    Array.unfold(
        Option.some(node.getRootNode()),
        Option.map((root) => [root, root instanceof ShadowRoot ? Option.some(root.host.getRootNode()) : Option.none()] as const),
    );

const follow = <A>(last: Held<A> | undefined, moving: Element | undefined, event: A, { x, y, over }: Point & { readonly over: Element }): Held<A> => {
    const point = { x, y };
    const found = scrollers(over);
    const had = last?.around ?? [];
    const isPast = had.some(({ element }) => element === moving) && found.every(({ element }) => element !== moving && had.some((outer) => outer.element === element));
    return { event, point, low: both((axis) => Number.min(last?.low[axis] ?? point[axis], point[axis])), high: both((axis) => Number.max(last?.high[axis] ?? point[axis], point[axis])), around: isPast ? had : found };
};

const pull = ({ free, frame: area }: ReturnType<typeof scrollers>[number], { point, low, high }: Pick<Held<unknown>, 'point' | 'low' | 'high'>, edge: number): Point => {
    const box = area();
    return both((axis) => {
        const { start, end, across } = axes[axis];
        const extent = box[end] - box[start];
        const depth = (near: number, farthest: number) => {
            const band = Number.min(extent * edge, farthest);
            const isBeside = Number.between(point[across], { minimum: box[axes[across].start] - band, maximum: box[axes[across].end] + band });
            return isBeside && band > 0 && near < band ? (1 - Number.max(near, 0) / band) ** 2 : 0;
        };
        const forward = depth(box[end] - point[axis], box[end] - low[axis]);
        const back = depth(point[axis] - box[start], high[axis] - box[start]);
        return free[axis] ? extent * (forward - back) : 0;
    });
};

const EdgeScroll = {
    Options,
    stream: <A>(node: Element, events: Stream.Stream<A>, at: (event: A) => (Point & { readonly over: Element }) | undefined, options: () => typeof Options.Type = () => ({})): Stream.Stream<A> =>
        Stream.callback<A>((queue) =>
            Effect.gen(function* () {
                const pulling = yield* FiberHandle.make<void>();
                const held = MutableRef.make<Held<A> | undefined>(undefined);
                const moving = MutableRef.make<{ readonly element?: Element; readonly owed: Point }>({ owed: still });
                const advance = (elapsed: number): void => {
                    const { edge = 0.2, speed = 2 } = options();
                    const now = MutableRef.get(held);
                    const last = MutableRef.get(moving);
                    const next = Array.findFirst(now?.around ?? [], (scroller) => {
                        const { element } = scroller;
                        const pulled = now === undefined ? still : pull(scroller, now, edge);
                        const owed = last.element === element ? last.owed : both((axis) => Math.sign(pulled[axis]));
                        const due = both((axis) => owed[axis] + pulled[axis] * Number.min((speed * elapsed) / 1000, 1));
                        const whole = both((axis) => Math.trunc(due[axis]));
                        const { scrollLeft, scrollTop } = element;
                        element.scrollBy({ left: whole.x, top: whole.y, behavior: 'instant' });
                        const isBlocked = (whole.x !== 0 || whole.y !== 0) && element.scrollLeft === scrollLeft && element.scrollTop === scrollTop;
                        return (pulled.x === 0 && pulled.y === 0) || isBlocked ? Option.none() : Option.some({ element, owed: both((axis) => due[axis] - whole[axis]) });
                    });
                    MutableRef.set(
                        moving,
                        Option.getOrElse(next, () => ({ owed: still })),
                    );
                };
                const frames = Stream.fromEffectRepeat(frame).pipe(
                    Stream.mapAccum(
                        () => Infinity,
                        (last, time) => [time, [Number.max(time - last, 0)]] as const,
                    ),
                    Stream.runForEach((elapsed) => Effect.sync(() => advance(elapsed))),
                );
                const hear = (event: A) => {
                    const spot = at(event);
                    const last = MutableRef.get(held);
                    MutableRef.set(held, spot && follow(last, MutableRef.get(moving).element, event, spot));
                    Queue.offerUnsafe(queue, event);
                    const begins = last === undefined ? Effect.asVoid(FiberHandle.run(pulling, frames)) : Effect.void;
                    return spot === undefined ? FiberHandle.clear(pulling) : begins;
                };
                yield* Stream.mergeAll(
                    roots(node).map((root) => Stream.fromEventListener(root, 'scroll', { capture: true, passive: true })),
                    { concurrency: 'unbounded' },
                ).pipe(
                    Stream.runForEach(() =>
                        Effect.sync(() => {
                            const now = MutableRef.get(held);
                            return now && Queue.offerUnsafe(queue, now.event);
                        }),
                    ),
                    Effect.forkScoped({ startImmediately: true }),
                );
                yield* Stream.runForEach(events, (event) => Effect.suspend(() => hear(event)));
                yield* Queue.end(queue);
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EdgeScroll };
