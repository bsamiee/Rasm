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

const apply = ({ origin, delta, factor, angle }: typeof Change.Type, transform: { readonly x: number; readonly y: number; readonly scale: number; readonly angle?: number }): { readonly x: number; readonly y: number; readonly scale: number; readonly angle: number } => {
    const offsetX = factor * (transform.x - origin.x);
    const offsetY = factor * (transform.y - origin.y);
    return { x: origin.x + delta.x + Math.cos(angle) * offsetX - Math.sin(angle) * offsetY, y: origin.y + delta.y + Math.sin(angle) * offsetX + Math.cos(angle) * offsetY, scale: transform.scale * factor, angle: (transform.angle ?? 0) + angle };
};

const clampTo = (limits: typeof RubberBand.Limits.Type) => Number.clamp({ minimum: -Infinity, maximum: Infinity, ...limits });

const stream = attach<typeof Args.Type, typeof Event.Type>(
    Effect.fnUntraced(function* ({ node, latest, emit }) {
        const signal = yield* Effect.abortSignal;
        const space = new CoordinateSpace(node);
        const schedule = yield* FiberHandle.makeRuntime<never>();
        const pending = MutableRef.make(Option.none<typeof Change.Type>());
        const coasting = MutableRef.make(Option.none<Process>());
        const scrolling = MutableRef.make(Option.none<boolean>());
        const pinching = MutableRef.make<'idle' | 'running' | 'halted'>('idle');
        const canPinch = () => {
            const { scale = true, rotate = false } = latest();
            return scale || rotate;
        };
        const preview = (change: typeof Change.Type) => {
            MutableRef.set(pending, Option.some(change));
            emit(Event.cases.Previewed.make({ change }));
        };
        const settle = (isCancelled = false) => {
            const pendingChange = MutableRef.getAndSet(pending, Option.none());
            MutableRef.set(scrolling, Option.none());
            coasting.pipe(MutableRef.getAndSet(Option.none()), Option.map(cancelFrame));
            Option.map(pendingChange, (change) => emit(isCancelled ? Event.cases.Cancelled.make({}) : Event.cases.Committed.make({ change })));
        };
        const interrupt = () => coasting.pipe(MutableRef.get, Option.isNone, settle);
        const coast = (from: typeof Change.Type, momentum: typeof Momentum.Options.Type) => {
            const { scroll = { x: {}, y: {} } } = latest();
            const startTime = time.now();
            const momentumByAxis = Record.map({ x: from.delta.x, y: from.delta.y }, (delta, axis) => {
                const freeMomentum = Momentum.make({ ...momentum, velocity: from.velocity[axis] });
                return Momentum.make({ ...freeMomentum, targetDistance: clampTo(scroll[axis])(delta + freeMomentum.distance) - delta });
            });
            const glide = ({ timestamp }: FrameData) => {
                const samples = Record.map(momentumByAxis, (axisMomentum) => axisMomentum.sample(timestamp - startTime));
                preview(Change.make({ ...from, delta: Record.map(samples, ({ offset }, axis) => from.delta[axis] + offset), velocity: Record.map(samples, ({ velocity }) => velocity) }));
                if (samples.x.settled && samples.y.settled) {
                    settle();
                }
            };
            MutableRef.set(coasting, Option.some(frame.update(glide, true)));
        };
        const press = (down: PointerEvent) => {
            const previewPan = ({ offset, velocity }: PanInfo) => preview(Change.make({ origin: Pan.toLocal(space, { x: down.clientX, y: down.clientY }), delta: offset, velocity }));
            settle();
            return {
                onMove: previewPan,
                onRelease: (pan: PanInfo) => {
                    const momentum = MotionToken.hasTravel(node) ? latest().momentum : undefined;
                    previewPan(pan);
                    Option.match(Option.all([MutableRef.get(pending), Option.fromUndefinedOr(momentum)]), { onNone: () => settle(), onSome: ([change, options]) => coast(change, options) });
                },
                onCancel: interrupt,
            };
        };
        const pan = yield* Pan.listen({
            node,
            space: Function.constant(space),
            latest,
            press,
            canPinch,
            isActive: () => Option.isSome(MutableRef.get(pending)) && Option.isNone(MutableRef.get(coasting)),
            onHalt: () => {
                MutableRef.update(pinching, (previous) => (previous === 'running' ? 'halted' : previous));
                interrupt();
            },
        });
        const pinch = ({ type }: globalThis.Event, { point, offset, scale, rotate }: PinchInfo) => {
            const { wheelSpeed = 1, scale: canScale = true, rotate: canRotate = false } = latest();
            const factor = type === 'wheel' ? scale ** wheelSpeed : scale;
            preview(Change.make({ origin: Pan.toLocal(space, { x: point.x - offset.x, y: point.y - offset.y }), delta: Pan.toLocal(space, { ...offset, w: 0 }), factor: canScale ? factor : 1, angle: canRotate ? (rotate * Math.PI) / 180 : 0 }));
        };
        yield* Effect.acquireRelease(
            Effect.sync(() =>
                addPinchListeners(
                    node,
                    () => [motionValue(1), motionValue(0), motionValue(0), motionValue(0)],
                    () => latest().disabled !== true && canPinch() && MutableRef.get(pinching) !== 'halted' && { rotate: false, pan: false, elastic: 0 },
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
        const resetPinch = () => {
            MutableRef.update(pinching, (previous) => (previous === 'halted' ? 'idle' : previous));
        };
        const zoom = (event: WheelEvent) => {
            const { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey, metaKey } = event;
            if (metaKey && !ctrlKey && canPinch() && latest().disabled !== true) {
                event.preventDefault();
                node.dispatchEvent(new WheelEvent('wheel', { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey: true, cancelable: true }));
            }
        };
        const panByWheel = (event: WheelEvent) => {
            Option.map(MutableRef.get(coasting), () => settle());
            const { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey, metaKey } = event;
            const { scroll = { x: { minimum: 0, maximum: 0 }, y: { minimum: 0, maximum: 0 } }, disabled = false } = latest();
            const unit = deltaMode === WheelEvent.DOM_DELTA_PAGE ? node.clientHeight : 1;
            const delta = Pan.toLocal(space, { x: -deltaX * unit, y: -deltaY * unit, w: 0 });
            const { origin, delta: previousDelta } = Option.getOrElse(MutableRef.get(pending), () => Change.make({ origin: Pan.toLocal(space, { x: clientX, y: clientY }) }));
            const isScrollable = !disabled && Option.isNone(MutableRef.get(pending)) && (clampTo(scroll.x)(delta.x) !== 0 || clampTo(scroll.y)(delta.y) !== 0);
            const isScrolling = !ctrlKey && !metaKey && scrolling.pipe(MutableRef.updateAndGet(Option.orElseSome(() => isScrollable)), Option.contains(true));
            if (isScrolling) {
                event.preventDefault();
                preview(Change.make({ origin, delta: { x: previousDelta.x + delta.x, y: previousDelta.y + delta.y } }));
            }
        };
        const endScroll = Effect.sync(() => {
            const isScrolling = Option.contains(MutableRef.getAndSet(scrolling, Option.none()), true);
            resetPinch();
            if (isScrolling) {
                settle();
            }
        });
        const scheduleScrollEnd = () => {
            schedule(Effect.delay(endScroll, latest().scrollEndDelay ?? SCROLL_END_DELAY));
        };
        const preventNativePinch = (event: TouchEvent) => {
            if (event.cancelable && event.touches.length > 1 && canPinch() && latest().disabled !== true) {
                event.preventDefault();
            }
        };
        node.addEventListener('pointerdown', resetPinch, { signal });
        node.addEventListener('touchmove', preventNativePinch, { signal, passive: false });
        node.addEventListener('wheel', zoom, { signal, passive: false });
        node.addEventListener('wheel', panByWheel, { signal, passive: false });
        node.addEventListener('wheel', scheduleScrollEnd, { signal, passive: true });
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
