import { Duration, Effect, Equal, MutableRef, Record, Schema } from 'effect';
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

// --- [TYPES] ---------------------------------------------------------------------------

const Bounds = Schema.TaggedUnion({ Box: { x: RubberBand.Limits, y: RubberBand.Limits }, Within: { selector: Schema.String } });

const Args = Schema.Struct({ ...Pan.fields, offset: Schema.optionalKey(Pan.Point), bounds: Schema.optionalKey(Bounds), rubberBand: Schema.optionalKey(RubberBand), momentum: Schema.optionalKey(Momentum.Options), snap: Schema.optionalKey(Snap.Places) });

const Event = Schema.TaggedUnion({ Started: { grip: Pan.Point }, Released: { offset: Pan.Point, velocity: Pan.Point, target: Pan.Point, heading: Schema.Finite }, Settled: { offset: Pan.Point }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const roomOf = (node: HTMLElement, shown: typeof Pan.Point.Type, bounds: typeof Bounds.Type) => {
    const held = node.getBoundingClientRect();
    const frame = ((Bounds.guards.Within(bounds) ? node.closest(bounds.selector) : node.parentElement) ?? node).getBoundingClientRect();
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
        const halt = () => {
            const style = getComputedStyle(node);
            const shown = Record.map({ x: '--drag-x', y: '--drag-y' }, (name) => Number.parseFloat(style.getPropertyValue(name) || '0'));
            const flights = node.getAnimations().filter(({ id }) => id === FLIGHT);
            flights.forEach((flight) => flight.cancel());
            place(shown);
            return shown;
        };
        const fly = ({ x, y }: Readonly<Record<'x' | 'y', readonly number[]>>, timing: KeyframeAnimationOptions) => {
            const offset = MutableRef.get(goal);
            const flight = node.animate({ '--drag-x': x.map((at) => `${at}px`), '--drag-y': y.map((at) => `${at}px`) }, { ...timing, id: FLIGHT });
            flight.addEventListener('finish', () => emit(Event.cases.Settled.make({ offset })));
            place(offset);
        };
        const ease = () => {
            const shown = halt();
            const target = MutableRef.get(goal);
            if (distance2D(shown, target) > 0) {
                fly({ x: [shown.x, target.x], y: [shown.y, target.y] }, MotionToken.timing(node, 'spatial'));
            }
        };
        const press = ({ clientX, clientY }: PointerEvent) => {
            const { bounds = Bounds.cases.Box.make({ x: {}, y: {} }), rubberBand = RubberBand.make({ resistance: 0.55 }), momentum = {}, snap = {} } = latest();
            const shown = halt();
            const { left, top, width, height } = node.getBoundingClientRect();
            const grip = { x: (2 * (clientX - left)) / width - 1, y: (2 * (clientY - top)) / height - 1 };
            const { extent, limits } = roomOf(node, shown, bounds);
            const start = Record.map(shown, (at, axis) => rubberBand.pull(at, limits[axis], extent[axis]));
            const pull = (offset: typeof Pan.Point.Type) => Record.map(start, (at, axis) => rubberBand.clamp(at + offset[axis], limits[axis], extent[axis]));
            return {
                started: () => emit(Event.cases.Started.make({ grip })),
                moved: ({ offset }: PanInfo) => place(Record.map(pull(offset), ({ value }) => value)),
                released: (pan: PanInfo) => {
                    const pulled = pull(pan.offset);
                    const travels = Number(MotionToken.hasTravel(node));
                    const offset = Record.map(pulled, ({ value }) => value);
                    const velocity = Record.map(pulled, ({ derivative }, axis) => travels * derivative * pan.velocity[axis]);
                    const landing = Record.map(offset, (at, axis) => at + Momentum.make({ ...momentum, velocity: velocity[axis] }).distance);
                    const target = Snap.land(snap, landing, limits);
                    const minimumDuration = Duration.millis(MotionToken.timing(node, 'spatial').duration);
                    const throws = Record.map(target, (at, axis) => Momentum.make({ ...momentum, velocity: velocity[axis], minimumDuration, targetDistance: at - offset[axis] }));
                    const duration = Duration.max(throws.x.duration, throws.y.duration);
                    const heading = Math.cos(Math.atan2(pan.velocity.y, pan.velocity.x) - Math.atan2(pan.offset.y, pan.offset.x));
                    emit(Event.cases.Released.make({ offset, velocity, target, heading }));
                    MutableRef.set(goal, target);
                    fly(
                        Record.map(throws, (thrown, axis) => thrown.offsets(duration).map((moved) => offset[axis] + moved)),
                        { duration: Duration.toMillis(duration) },
                    );
                },
                cancelled: (hasMoved: boolean) => {
                    if (hasMoved) {
                        emit(Event.cases.Cancelled.make({}));
                    }
                    ease();
                },
            };
        };
        const pan = yield* Pan.listen({ node, latest, press });
        place(MutableRef.get(goal));
        return ({ offset }, previous): void => {
            const target = MutableRef.get(goal);
            const next = offset === undefined || Equal.equals(offset, previous.offset) ? target : offset;
            MutableRef.set(goal, next);
            pan.follow();
            if (distance2D(target, next) > 0 && !pan.isHeld()) {
                ease();
            }
        };
    }),
);

const Drag = Object.assign(Mount.makeStream('Drag', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drag };
