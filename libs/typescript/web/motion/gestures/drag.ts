import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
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

// --- [TYPES] ---------------------------------------------------------------------------

const Bounds = Schema.TaggedUnion({ Box: RubberBand.Bounds.fields, Within: { selector: Schema.String } });

const Args = Schema.Struct({ ...Pan.fields, velocityWindow: Schema.optionalKey(Schema.Duration), offset: Schema.optionalKey(Pan.Point), bounds: Schema.optionalKey(Bounds), rubberBand: Schema.optionalKey(RubberBand), momentum: Schema.optionalKey(Momentum.Options), snap: Schema.optionalKey(Snap.Places) });

const Event = Schema.TaggedUnion({ Started: { grip: Pan.Point }, Released: { offset: Pan.Point, velocity: Pan.Point, target: Pan.Point, heading: Schema.Finite }, Settled: { offset: Pan.Point }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const boxOf = (element: HTMLElement, space: CoordinateSpace): DOMRect => {
    const { p1, p2, p3, p4 } = DOMQuad.fromRect(new DOMRect(-element.clientLeft, -element.clientTop, element.offsetWidth, element.offsetHeight));
    const toSpace = space.fromClient().multiply(new CoordinateSpace(element).fromClient().inverse());
    return new DOMQuad(toSpace.transformPoint(p1), toSpace.transformPoint(p2), toSpace.transformPoint(p3), toSpace.transformPoint(p4)).getBounds();
};

const boundsOf = (elementBox: DOMRect, frame: DOMRect, offset: typeof Pan.Point.Type, bounds: typeof Bounds.Type) => {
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
        const goal = MutableRef.make<typeof Pan.Point.Type>(latest().offset ?? { x: 0, y: 0 });
        const place = ({ x, y }: typeof Pan.Point.Type) => {
            node.style.setProperty('--drag-x', `${x}px`);
            node.style.setProperty('--drag-y', `${y}px`);
        };
        const stopAnimation = () => {
            const style = getComputedStyle(node);
            const readOffset = () => Record.map({ x: '--drag-x', y: '--drag-y' }, (name) => Number.parseFloat(style.getPropertyValue(name) || '0'));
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
        const animate = ({ x, y }: Readonly<Record<keyof typeof Pan.Point.Type, readonly number[]>>, timing: KeyframeAnimationOptions) => node.animate({ '--drag-x': x.map((value) => `${value}px`), '--drag-y': y.map((value) => `${value}px`) }, { ...timing, id: FLIGHT });
        const animateOffset = (path: Readonly<Record<keyof typeof Pan.Point.Type, readonly number[]>>, timing: KeyframeAnimationOptions) => {
            const offset = MutableRef.get(goal);
            animate(path, timing).addEventListener('finish', () => emit(Event.cases.Settled.make({ offset })));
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
            const pointer = Pan.toLocal(space, { x: clientX, y: clientY });
            const grip = { x: (2 * (pointer.x - elementBox.x)) / elementBox.width - 1, y: (2 * (pointer.y - elementBox.y)) / elementBox.height - 1 };
            const slack = MutableRef.make<typeof Pan.Point.Type>({ x: 0, y: 0 });
            const startPull = Record.map(currentOffset, (value, axis) => rubberBand.invert(value, limits[axis], extent[axis]));
            const resist = (offset: typeof Pan.Point.Type) => Record.map(startPull, (pull, axis) => rubberBand.clamp(pull + offset[axis] - MutableRef.get(slack)[axis], limits[axis], extent[axis]));
            return {
                onStart: (offset: typeof Pan.Point.Type) => {
                    MutableRef.set(slack, offset);
                    emit(Event.cases.Started.make({ grip }));
                },
                onMove: ({ offset }: PanInfo) => place(Record.map(resist(offset), ({ value }) => value)),
                onRelease: (pan: PanInfo) => {
                    const resistedOffset = resist(pan.offset);
                    const travelFactor = Number(MotionToken.hasTravel(node));
                    const offset = Record.map(resistedOffset, ({ value }) => value);
                    const velocity = Record.map(resistedOffset, ({ derivative }, axis) => travelFactor * derivative * pan.velocity[axis]);
                    const landing = Record.map(offset, (value, axis) => value + Momentum.make({ ...momentum, velocity: velocity[axis] }).distance);
                    const target = Snap.resolvePoint(snap, landing, limits);
                    const minimumDuration = Duration.millis(MotionToken.timing(node, 'spatial').duration);
                    const momentumByAxis = Record.map(target, (value, axis) => Momentum.make({ ...momentum, velocity: velocity[axis], minimumDuration, targetDistance: value - offset[axis] }));
                    const duration = Duration.max(momentumByAxis.x.duration, momentumByAxis.y.duration);
                    const heading = Math.cos(Math.atan2(pan.velocity.y, pan.velocity.x) - Math.atan2(pan.offset.y, pan.offset.x));
                    emit(Event.cases.Released.make({ offset, velocity, target, heading }));
                    MutableRef.set(goal, target);
                    animateOffset(
                        Record.map(momentumByAxis, (axisMomentum, axis) => axisMomentum.offsets(duration).map((distance) => offset[axis] + distance)),
                        { duration: Duration.toMillis(duration) },
                    );
                },
                onCancel: (hasMoved: boolean) => {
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
            if (distance2D(target, next) > 0 && !pan.isPressed()) {
                animateToTarget();
            }
        };
    }),
);

const Drag = Object.assign(Mount.makeStream('Drag', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drag };
