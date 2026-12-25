import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Duration, Effect, FiberHandle, Function, MutableRef, Number, Option, Record, Schema } from 'effect';
import { Mount } from 'effect/ui';
import { addPinchListeners, cancelFrame, type FrameData, frame, motionValue, type PanInfo, type PinchInfo, type Process, time } from 'motion-dom';
import { attach } from '#/attach';
import { Pan } from '#/gestures/pan';
import { Momentum } from '#/momentum';
import { RubberBand } from '#/rubber-band';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const SCROLL_END_DELAY = Duration.millis(150);

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    ...Pan.fields,
    pan: Schema.optionalKey(Schema.Boolean),
    scale: Schema.optionalKey(Schema.Boolean),
    rotate: Schema.optionalKey(Schema.Boolean),
    scroll: Schema.optionalKey(Schema.Struct({ x: RubberBand.Limits, y: RubberBand.Limits })),
    wheelSpeed: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    scrollEndDelay: Schema.optionalKey(Schema.Duration),
    momentum: Schema.optionalKey(Momentum.Options),
});

const Still = Pan.Point.pipe(Schema.withConstructorDefault(Effect.succeed({ x: 0, y: 0 })));

const Change = Schema.Struct({ origin: Pan.Point, delta: Still, factor: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), angle: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))), velocity: Still });

const Event = Schema.TaggedUnion({ Tapped: { point: Pan.Point, count: Schema.Int }, Previewed: { change: Change }, Committed: { change: Change }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const apply = ({ origin, delta, factor, angle }: typeof Change.Type, placed: { readonly x: number; readonly y: number; readonly scale: number; readonly angle?: number }): { readonly x: number; readonly y: number; readonly scale: number; readonly angle: number } => {
    const across = factor * (placed.x - origin.x);
    const down = factor * (placed.y - origin.y);
    return { x: origin.x + delta.x + Math.cos(angle) * across - Math.sin(angle) * down, y: origin.y + delta.y + Math.sin(angle) * across + Math.cos(angle) * down, scale: placed.scale * factor, angle: (placed.angle ?? 0) + angle };
};

const inside = (limits: typeof RubberBand.Limits.Type) => Number.clamp({ minimum: -Infinity, maximum: Infinity, ...limits });

const stream = attach<typeof Args.Type, typeof Event.Type>(
    Effect.fnUntraced(function* ({ node, latest, emit }) {
        const signal = yield* Effect.abortSignal;
        const space = new CoordinateSpace(node);
        const schedule = yield* FiberHandle.makeRuntime<never>();
        const pending = MutableRef.make(Option.none<typeof Change.Type>());
        const coasting = MutableRef.make(Option.none<Process>());
        const scrolling = MutableRef.make(Option.none<boolean>());
        const pinching = MutableRef.make<'idle' | 'running' | 'halted'>('idle');
        const pinches = () => {
            const { scale = true, rotate = false } = latest();
            return scale || rotate;
        };
        const preview = (change: typeof Change.Type) => {
            MutableRef.set(pending, Option.some(change));
            emit(Event.cases.Previewed.make({ change }));
        };
        const settle = (isCancelled = false) => {
            const last = MutableRef.getAndSet(pending, Option.none());
            MutableRef.set(scrolling, Option.none());
            coasting.pipe(MutableRef.getAndSet(Option.none()), Option.map(cancelFrame));
            Option.map(last, (change) => emit(isCancelled ? Event.cases.Cancelled.make({}) : Event.cases.Committed.make({ change })));
        };
        const drop = () => coasting.pipe(MutableRef.get, Option.isNone, settle);
        const coast = (from: typeof Change.Type, momentum: typeof Momentum.Options.Type) => {
            const { scroll = { x: {}, y: {} } } = latest();
            const since = time.now();
            const throws = Record.map({ x: from.delta.x, y: from.delta.y }, (delta, axis) => {
                const free = Momentum.make({ ...momentum, velocity: from.velocity[axis] });
                return Momentum.make({ ...free, targetDistance: inside(scroll[axis])(delta + free.distance) - delta });
            });
            const glide = ({ timestamp }: FrameData) => {
                const at = Record.map(throws, (thrown) => thrown.sample(timestamp - since));
                preview(Change.make({ ...from, delta: Record.map(at, ({ offset }, axis) => from.delta[axis] + offset), velocity: Record.map(at, ({ velocity }) => velocity) }));
                if (at.x.settled && at.y.settled) {
                    settle();
                }
            };
            MutableRef.set(coasting, Option.some(frame.update(glide, true)));
        };
        const press = (down: PointerEvent) => {
            const moved = ({ offset, velocity }: PanInfo) => preview(Change.make({ origin: Pan.toLocal(space, { x: down.clientX, y: down.clientY }), delta: offset, velocity }));
            settle();
            return {
                moved,
                released: (pan: PanInfo) => {
                    const momentum = MotionToken.hasTravel(node) ? latest().momentum : undefined;
                    moved(pan);
                    Option.match(Option.all([MutableRef.get(pending), Option.fromUndefinedOr(momentum)]), { onNone: () => settle(), onSome: ([from, thrown]) => coast(from, thrown) });
                },
                cancelled: drop,
            };
        };
        const pan = yield* Pan.listen({
            node,
            space: Function.constant(space),
            latest,
            press,
            pinches,
            holds: () => Option.isSome(MutableRef.get(pending)) && Option.isNone(MutableRef.get(coasting)),
            dropped: () => {
                MutableRef.update(pinching, (previous) => (previous === 'running' ? 'halted' : previous));
                drop();
            },
        });
        const pinch = ({ type }: globalThis.Event, { point, offset, scale, rotate }: PinchInfo) => {
            const { wheelSpeed = 1, scale: scales = true, rotate: turns = false } = latest();
            const factor = type === 'wheel' ? scale ** wheelSpeed : scale;
            preview(Change.make({ origin: Pan.toLocal(space, { x: point.x - offset.x, y: point.y - offset.y }), delta: Pan.toLocal(space, { ...offset, w: 0 }), factor: scales ? factor : 1, angle: turns ? (rotate * Math.PI) / 180 : 0 }));
        };
        yield* Effect.acquireRelease(
            Effect.sync(() =>
                addPinchListeners(
                    node,
                    () => [motionValue(1), motionValue(0), motionValue(0), motionValue(0)],
                    () => latest().disabled !== true && pinches() && MutableRef.get(pinching) !== 'halted' && { rotate: false, pan: false, elastic: 0 },
                    () => {
                        settle();
                        pan.cancel();
                        MutableRef.set(pinching, 'running');
                        return {
                            onPinch: pinch,
                            onComplete: ({ type }) => {
                                MutableRef.update(pinching, (previous) => (previous === 'running' ? 'idle' : previous));
                                settle(type === 'pointercancel');
                            },
                        };
                    },
                ),
            ),
            (remove) => Effect.sync(remove),
        );
        const rest = () => {
            MutableRef.update(pinching, (previous) => (previous === 'halted' ? 'idle' : previous));
        };
        const zoom = (event: WheelEvent) => {
            const { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey, metaKey } = event;
            if (metaKey && !ctrlKey && pinches() && latest().disabled !== true) {
                event.preventDefault();
                node.dispatchEvent(new WheelEvent('wheel', { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey: true, cancelable: true }));
            }
        };
        const roll = (event: WheelEvent) => {
            Option.map(MutableRef.get(coasting), () => settle());
            const { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey, metaKey } = event;
            const { scroll = { x: { minimum: 0, maximum: 0 }, y: { minimum: 0, maximum: 0 } }, disabled = false } = latest();
            const unit = deltaMode === WheelEvent.DOM_DELTA_PAGE ? node.clientHeight : 1;
            const delta = Pan.toLocal(space, { x: -deltaX * unit, y: -deltaY * unit, w: 0 });
            const { origin, delta: before } = Option.getOrElse(MutableRef.get(pending), () => Change.make({ origin: Pan.toLocal(space, { x: clientX, y: clientY }) }));
            const isScrollable = !disabled && Option.isNone(MutableRef.get(pending)) && (inside(scroll.x)(delta.x) !== 0 || inside(scroll.y)(delta.y) !== 0);
            const taken = !ctrlKey && !metaKey && scrolling.pipe(MutableRef.updateAndGet(Option.orElseSome(() => isScrollable)), Option.contains(true));
            if (taken) {
                event.preventDefault();
                preview(Change.make({ origin, delta: { x: before.x + delta.x, y: before.y + delta.y } }));
            }
        };
        const ended = Effect.sync(() => {
            const taken = Option.contains(MutableRef.getAndSet(scrolling, Option.none()), true);
            rest();
            if (taken) {
                settle();
            }
        });
        const wait = () => {
            schedule(Effect.delay(ended, latest().scrollEndDelay ?? SCROLL_END_DELAY));
        };
        const refuse = (event: TouchEvent) => {
            if (event.cancelable && event.touches.length > 1 && pinches() && latest().disabled !== true) {
                event.preventDefault();
            }
        };
        node.addEventListener('pointerdown', rest, { signal });
        node.addEventListener('touchmove', refuse, { signal, passive: false });
        node.addEventListener('wheel', zoom, { signal, passive: false });
        node.addEventListener('wheel', roll, { signal, passive: false });
        node.addEventListener('wheel', wait, { signal, passive: true });
        node.addEventListener(
            'click',
            (event) => {
                if (event.detail > 0 && Pan.canStart(node, event, latest())) {
                    emit(Event.cases.Tapped.make({ point: Pan.toLocal(space, { x: event.clientX, y: event.clientY }), count: event.detail }));
                }
            },
            { signal },
        );
        return pan.follow;
    }),
);

const PanZoom = Object.assign(Mount.makeStream('PanZoom', { args: Args }, stream), { Args, Change, Event, stream, apply });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoom };
