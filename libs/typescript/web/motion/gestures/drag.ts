import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Point } from '@rasm/web-interaction/point';
import { Duration, Effect, Equal, MutableRef, Record, Schema } from 'effect';
import { Mount } from 'effect/ui';
import { distance2D, type PanInfo } from 'motion-dom';
import { velocityPerSecond } from 'motion-utils';
import { attach } from '#/attach';
import { Pan } from '#/gestures/pan';
import { Snap } from '#/gestures/snap';
import { Momentum } from '#/momentum';
import { RubberBand } from '#/rubber-band';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const FLIGHT = 'drag';

const properties = { x: '--drag-x', y: '--drag-y' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Bounds = Schema.TaggedUnion({ Box: RubberBand.Bounds.fields, Within: { selector: Schema.String } });

const Args = Schema.Struct({ ...Pan.fields, velocityWindow: Schema.optionalKey(Schema.Duration), offset: Schema.optionalKey(Point), bounds: Schema.optionalKey(Bounds), rubberBand: Schema.optionalKey(RubberBand), momentum: Schema.optionalKey(Momentum.Options), snap: Schema.optionalKey(Snap.Places) });

const Event = Schema.TaggedUnion({ Started: { grip: Point }, Released: { offset: Point, velocity: Point, target: Point, heading: Schema.Finite }, Settled: { offset: Point }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const boxOf = (element: HTMLElement, space: CoordinateSpace): DOMRect => {
    const toSpace = space.fromClient().multiply(new CoordinateSpace(element).fromClient().inverse());
    return CoordinateSpace.bounds({ x: -element.clientLeft, y: -element.clientTop, width: element.offsetWidth, height: element.offsetHeight }, toSpace);
};

const boundsOf = (elementBox: DOMRect, frame: DOMRect, offset: Point, bounds: typeof Bounds.Type) => {
    const extent = { x: frame.width, y: frame.height };
    const spare = { x: frame.width - elementBox.width, y: frame.height - elementBox.height };
    const limits = Bounds.match(bounds, {
        Box: ({ x, y }): typeof RubberBand.Bounds.Type => ({ x, y }),
        Within: () =>
            Record.map(offset, (value, axis) => {
                const start = value + frame[axis] - elementBox[axis];
                return { minimum: Math.min(start, start + spare[axis]), maximum: Math.max(start, start + spare[axis]) };
            }),
    });
    return { extent, limits };
};

const stream = attach<typeof Args.Type, typeof Event.Type>(
    Effect.fnUntraced(function* ({ node, latest, emit }) {
        const goal = MutableRef.make<Point>(latest().offset ?? { x: 0, y: 0 });
        const place = (offset: Point) => Record.toEntries(properties).forEach(([axis, name]) => node.style.setProperty(name, `${offset[axis]}px`));
        const stopAnimation = () => {
            const style = getComputedStyle(node);
            const readOffset = () => Record.map(properties, (name) => Number.parseFloat(style.getPropertyValue(name) || '0'));
            const flights = node.getAnimations().filter(({ id }) => id === FLIGHT);
            const rewind = flights.reduce((interval, { currentTime }) => Math.min(interval, Number(currentTime)), Duration.toMillis(latest().velocityWindow ?? 8));
            const offset = readOffset();
            flights.forEach((flight) => {
                Object.assign(flight, { currentTime: Number(flight.currentTime) - rewind });
            });
            const previousOffset = readOffset();
            flights.forEach((flight) => flight.cancel());
            place(offset);
            return { offset, velocity: Record.map(offset, (value, axis) => velocityPerSecond(value - previousOffset[axis], rewind)) };
        };
        const animate = (path: Readonly<Record<keyof Point, readonly number[]>>, timing: KeyframeAnimationOptions) =>
            node.animate(
                Record.mapEntries(properties, (name, axis) => [name, path[axis].map((value) => `${value}px`)]),
                { ...timing, id: FLIGHT },
            );
        const animateOffset = (...args: Parameters<typeof animate>) => {
            const offset = MutableRef.get(goal);
            animate(...args).addEventListener('finish', () => emit(Event.cases.Settled.make({ offset })));
            place(offset);
        };
        const animateToTarget = () => {
            const { offset, velocity } = stopAnimation();
            const target = MutableRef.get(goal);
            const timing = MotionToken.timing(node, 'spatial');
            if (distance2D(offset, target) > 0) {
                animateOffset({ x: [offset.x, target.x], y: [offset.y, target.y] }, timing);
            }
            if (Math.hypot(velocity.x, velocity.y) > 0) {
                animate(
                    Record.map(velocity, (axisVelocity) => Momentum.make({ velocity: axisVelocity, targetDistance: 0, minimumDuration: Duration.millis(timing.duration) }).offsets()),
                    { duration: timing.duration, composite: 'add' },
                );
            }
        };
        const press = ({ clientX, clientY }: PointerEvent, space: CoordinateSpace) => {
            const { bounds = Bounds.cases.Box.make({ x: {}, y: {} }), rubberBand = RubberBand.make({ resistance: 0.55 }), momentum = {}, snap = {} } = latest();
            const { offset: currentOffset } = stopAnimation();
            const elementBox = boxOf(node, space);
            const frame = boxOf((Bounds.guards.Within(bounds) ? node.closest<HTMLElement>(bounds.selector) : node.parentElement) ?? node, space);
            const { extent, limits } = boundsOf(elementBox, frame, currentOffset, bounds);
            const grip = Point.normalized(space.toLocal({ x: clientX, y: clientY }), elementBox);
            const slack = MutableRef.make<Point>({ x: 0, y: 0 });
            const startPull = Record.map(currentOffset, (value, axis) => rubberBand.invert(value, limits[axis], extent[axis]));
            const resist = (offset: Point) => Record.map(startPull, (pull, axis) => rubberBand.clamp(pull + offset[axis] - MutableRef.get(slack)[axis], limits[axis], extent[axis]));
            return {
                onStart: (offset: Point) => {
                    MutableRef.set(slack, offset);
                    emit(Event.cases.Started.make({ grip }));
                },
                onMove: ({ offset }: PanInfo) => place(Record.map(resist(offset), ({ value }) => value)),
                onRelease: (pan: PanInfo) => {
                    const resistedOffset = resist(pan.offset);
                    const travelFactor = Number(MotionToken.hasTravel(node));
                    const offset = Record.map(resistedOffset, ({ value }) => value);
                    const velocity = Record.map(resistedOffset, ({ derivative }, axis) => travelFactor * derivative * pan.velocity[axis]);
                    const { target, axes, duration } = Momentum.project(offset, velocity, { ...momentum, minimumDuration: Duration.millis(MotionToken.timing(node, 'spatial').duration), destination: (landing) => Snap.resolvePoint(snap, landing, limits) });
                    const heading = Math.cos(Math.atan2(pan.velocity.y, pan.velocity.x) - Math.atan2(pan.offset.y, pan.offset.x));
                    emit(Event.cases.Released.make({ offset, velocity, target, heading }));
                    MutableRef.set(goal, target);
                    animateOffset(
                        Record.map(axes, (axisMomentum, axis) => axisMomentum.offsets(duration).map((distance) => offset[axis] + distance)),
                        { duration: Duration.toMillis(duration) },
                    );
                },
                onCancel: (hasMoved: boolean) => {
                    (hasMoved ? emit : undefined)?.(Event.cases.Cancelled.make({}));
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
            if (distance2D(target, next) > 0 && !pan.isPressed()) {
                animateToTarget();
            }
        };
    }),
);

const Drag = Object.assign(Mount.makeStream('Drag', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drag };
