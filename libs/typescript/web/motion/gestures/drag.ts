import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Duration, Effect, Equal, MutableRef, Number, Record, Schema } from 'effect';
import { Mount } from 'effect/ui';
import { distance2D, type PanInfo } from 'motion-dom';
import { attach } from '#/attach';
import { Pan } from '#/gestures/pan';
import { Snap } from '#/gestures/snap';
import { Momentum } from '#/momentum';
import { RubberBand } from '#/rubber-band';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const FLIGHT = 'drag';

const GLANCE = 8;

// --- [TYPES] ---------------------------------------------------------------------------

const Bounds = Schema.TaggedUnion({ Box: { x: RubberBand.Limits, y: RubberBand.Limits }, Within: { selector: Schema.String } });

const Args = Schema.Struct({ ...Pan.fields, offset: Schema.optionalKey(Pan.Point), bounds: Schema.optionalKey(Bounds), rubberBand: Schema.optionalKey(RubberBand), momentum: Schema.optionalKey(Momentum.Options), snap: Schema.optionalKey(Snap.Places) });

const Event = Schema.TaggedUnion({ Started: { grip: Pan.Point }, Released: { offset: Pan.Point, velocity: Pan.Point, target: Pan.Point, heading: Schema.Finite }, Settled: { offset: Pan.Point }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const boxOf = (element: HTMLElement, space: CoordinateSpace): DOMRect => {
    const { p1, p2, p3, p4 } = DOMQuad.fromRect(new DOMRect(-element.clientLeft, -element.clientTop, element.offsetWidth, element.offsetHeight));
    const across = space.fromClient().multiply(new CoordinateSpace(element).fromClient().inverse());
    return new DOMQuad(across.transformPoint(p1), across.transformPoint(p2), across.transformPoint(p3), across.transformPoint(p4)).getBounds();
};

const boundsOf = (held: DOMRect, frame: DOMRect, shown: typeof Pan.Point.Type, bounds: typeof Bounds.Type) => {
    const extent = { x: frame.width, y: frame.height };
    const spare = { x: frame.width - held.width, y: frame.height - held.height };
    const inside = Record.map(shown, (at, axis) => {
        const start = at + frame[axis] - held[axis];
        return { minimum: Math.min(start, start + spare[axis]), maximum: Math.max(start, start + spare[axis]) };
    });
    return { extent, limits: Bounds.match(bounds, { Box: ({ x, y }): Readonly<Record<'x' | 'y', typeof RubberBand.Limits.Type>> => ({ x, y }), Within: () => inside }) };
};

const stream = attach<typeof Args.Type, typeof Event.Type>(
    Effect.fnUntraced(function* ({ node, latest, emit }) {
        const goal = MutableRef.make<typeof Pan.Point.Type>(latest().offset ?? { x: 0, y: 0 });
        const place = ({ x, y }: typeof Pan.Point.Type) => {
            node.style.setProperty('--drag-x', `${x}px`);
            node.style.setProperty('--drag-y', `${y}px`);
        };
        const stopAnimation = () => {
            const style = getComputedStyle(node);
            const read = () => Record.map({ x: '--drag-x', y: '--drag-y' }, (name) => globalThis.Number.parseFloat(style.getPropertyValue(name) || '0'));
            const flights = node.getAnimations().filter(({ id }) => id === FLIGHT);
            const passed = Number.ReducerMin.combineAll([GLANCE, ...flights.map(({ currentTime }) => globalThis.Number(currentTime))]);
            const shown = read();
            flights.forEach((flight) => {
                Object.assign(flight, { currentTime: globalThis.Number(flight.currentTime) - passed });
            });
            const before = read();
            flights.forEach((flight) => flight.cancel());
            place(shown);
            return { shown, speed: Record.map(shown, (at, axis) => (1000 * (at - before[axis])) / (passed || 1)) };
        };
        const animate = ({ x, y }: Readonly<Record<'x' | 'y', readonly number[]>>, timing: KeyframeAnimationOptions) => node.animate({ '--drag-x': x.map((at) => `${at}px`), '--drag-y': y.map((at) => `${at}px`) }, { ...timing, id: FLIGHT });
        const animateOffset = (path: Readonly<Record<'x' | 'y', readonly number[]>>, timing: KeyframeAnimationOptions) => {
            const offset = MutableRef.get(goal);
            animate(path, timing).addEventListener('finish', () => emit(Event.cases.Settled.make({ offset })));
            place(offset);
        };
        const animateToTarget = () => {
            const { shown, speed } = stopAnimation();
            const target = MutableRef.get(goal);
            const timing = MotionToken.timing(node, 'spatial');
            if (distance2D(shown, target) > 0) {
                animateOffset({ x: [shown.x, target.x], y: [shown.y, target.y] }, timing);
            }
            if (Math.hypot(speed.x, speed.y) > 0) {
                animate(
                    Record.map(speed, (velocity) => Momentum.make({ velocity, targetDistance: 0, minimumDuration: Duration.millis(timing.duration) }).offsets()),
                    { duration: timing.duration, composite: 'add' },
                );
            }
        };
        const press = ({ clientX, clientY }: PointerEvent, space: CoordinateSpace) => {
            const { bounds = Bounds.cases.Box.make({ x: {}, y: {} }), rubberBand = RubberBand.make({ resistance: 0.55 }), momentum = {}, snap = {} } = latest();
            const { shown } = stopAnimation();
            const held = boxOf(node, space);
            const frame = boxOf((Bounds.guards.Within(bounds) ? node.closest<HTMLElement>(bounds.selector) : node.parentElement) ?? node, space);
            const { extent, limits } = boundsOf(held, frame, shown, bounds);
            const pointer = Pan.toLocal(space, { x: clientX, y: clientY });
            const grip = { x: (2 * (pointer.x - held.x)) / held.width - 1, y: (2 * (pointer.y - held.y)) / held.height - 1 };
            const slack = MutableRef.make<typeof Pan.Point.Type>({ x: 0, y: 0 });
            const start = Record.map(shown, (at, axis) => rubberBand.invert(at, limits[axis], extent[axis]));
            const resistedOffset = (offset: typeof Pan.Point.Type) => Record.map(start, (at, axis) => rubberBand.clamp(at + offset[axis] - MutableRef.get(slack)[axis], limits[axis], extent[axis]));
            return {
                started: (way: typeof Pan.Point.Type) => {
                    MutableRef.set(slack, way);
                    emit(Event.cases.Started.make({ grip }));
                },
                moved: ({ offset }: PanInfo) => place(Record.map(resistedOffset(offset), ({ value }) => value)),
                released: (pan: PanInfo) => {
                    const pulled = resistedOffset(pan.offset);
                    const travelFactor = globalThis.Number(MotionToken.hasTravel(node));
                    const offset = Record.map(pulled, ({ value }) => value);
                    const velocity = Record.map(pulled, ({ derivative }, axis) => travelFactor * derivative * pan.velocity[axis]);
                    const landing = Record.map(offset, (at, axis) => at + Momentum.make({ ...momentum, velocity: velocity[axis] }).distance);
                    const target = Snap.resolvePoint(snap, landing, limits);
                    const minimumDuration = Duration.millis(MotionToken.timing(node, 'spatial').duration);
                    const throws = Record.map(target, (at, axis) => Momentum.make({ ...momentum, velocity: velocity[axis], minimumDuration, targetDistance: at - offset[axis] }));
                    const duration = Duration.max(throws.x.duration, throws.y.duration);
                    const heading = Math.cos(Math.atan2(pan.velocity.y, pan.velocity.x) - Math.atan2(pan.offset.y, pan.offset.x));
                    emit(Event.cases.Released.make({ offset, velocity, target, heading }));
                    MutableRef.set(goal, target);
                    animateOffset(
                        Record.map(throws, (thrown, axis) => thrown.offsets(duration).map((moved) => offset[axis] + moved)),
                        { duration: Duration.toMillis(duration) },
                    );
                },
                cancelled: (hasMoved: boolean) => {
                    if (hasMoved) {
                        emit(Event.cases.Cancelled.make({}));
                    }
                    animateToTarget();
                },
            };
        };
        const pan = yield* Pan.listen({ node, space: () => new CoordinateSpace(node.parentElement ?? node), latest, press });
        place(MutableRef.get(goal));
        return ({ offset }, previous): void => {
            const target = MutableRef.get(goal);
            const next = offset === undefined || Equal.equals(offset, previous.offset) ? target : offset;
            MutableRef.set(goal, next);
            pan.follow();
            if (distance2D(target, next) > 0 && !pan.isHeld()) {
                animateToTarget();
            }
        };
    }),
);

const Drag = Object.assign(Mount.makeStream('Drag', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drag };
