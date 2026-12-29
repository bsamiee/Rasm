import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Point } from '@rasm/web-interaction/point';
import { Effect, FiberHandle, Function, MutableRef, Option, Record, Schema, UndefinedOr } from 'effect';
import { Mount } from 'effect/ui';
import { addPinchListeners, cancelFrame, type FrameData, frame, motionValue, type PanInfo, type PinchInfo, type Process, time } from 'motion-dom';
import { attach } from '#/attach';
import { Pan } from '#/gestures/pan';
import { Momentum } from '#/momentum';
import { RubberBand } from '#/rubber-band';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const FIXED = { minimum: 0, maximum: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    ...Pan.fields,
    pan: Schema.optionalKey(Schema.Boolean),
    scale: Schema.optionalKey(Schema.Boolean),
    rotate: Schema.optionalKey(Schema.Boolean),
    scroll: Schema.optionalKey(RubberBand.Bounds),
    zoomByWheel: Schema.optionalKey(Schema.Boolean),
    wheelSpeed: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    scrollEndDelay: Schema.optionalKey(Schema.Duration),
    momentum: Schema.optionalKey(Momentum.Options),
});

const Still = Point.pipe(Schema.withConstructorDefault(Effect.succeed({ x: 0, y: 0 })));

const Change = Schema.Struct({ origin: Point, delta: Still, factor: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), angle: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))), velocity: Still });

const Event = Schema.TaggedUnion({ Tapped: { point: Point, count: Schema.Int }, Previewed: { change: Change }, Committed: { change: Change }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const apply = ({ origin, delta, factor, angle }: typeof Change.Type, transform: Point & { readonly scale: number; readonly angle?: number }) => {
    const offsetX = factor * (transform.x - origin.x);
    const offsetY = factor * (transform.y - origin.y);
    return { x: origin.x + delta.x + Math.cos(angle) * offsetX - Math.sin(angle) * offsetY, y: origin.y + delta.y + Math.sin(angle) * offsetX + Math.cos(angle) * offsetY, scale: transform.scale * factor, angle: (transform.angle ?? 0) + angle } as const;
};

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
            return change;
        };
        const stop = () => {
            coasting.pipe(MutableRef.getAndSet(Option.none()), Option.map(cancelFrame));
        };
        yield* Effect.addFinalizer(() => Effect.sync(stop));
        const settle = (isCancelled = false) => {
            const pendingChange = MutableRef.getAndSet(pending, Option.none());
            MutableRef.set(scrolling, Option.none());
            stop();
            Option.map(pendingChange, (change) => emit(isCancelled ? Event.cases.Cancelled.make({}) : Event.cases.Committed.make({ change })));
        };
        const interrupt = () => coasting.pipe(MutableRef.get, Option.isNone, settle);
        const coast = (from: typeof Change.Type, momentum: typeof Momentum.Options.Type) => {
            const { scroll = { x: {}, y: {} } } = latest();
            const startTime = time.now();
            const { axes } = Momentum.project(from.delta, from.velocity, { ...momentum, destination: (landing) => Record.map(landing, (value, axis) => RubberBand.constrain(value, scroll[axis])) });
            const glide = ({ timestamp }: FrameData) => {
                const samples = Record.map(axes, (axisMomentum) => axisMomentum.sample(timestamp - startTime));
                preview(Change.make({ ...from, delta: Record.map(samples, ({ offset }, axis) => from.delta[axis] + offset), velocity: Record.map(samples, ({ velocity }) => velocity) }));
                if (samples.x.settled && samples.y.settled) {
                    settle();
                }
            };
            MutableRef.set(coasting, Option.some(frame.update(glide, true)));
        };
        const press = (down: PointerEvent) => {
            const previewPan = ({ offset, velocity }: PanInfo) => preview(Change.make({ origin: space.toLocal({ x: down.clientX, y: down.clientY }), delta: offset, velocity }));
            settle();
            return {
                onMove: previewPan,
                onRelease: (pan: PanInfo) => {
                    const momentum = MotionToken.hasTravel(node) ? latest().momentum : undefined;
                    const change = previewPan(pan);
                    UndefinedOr.match(momentum, { onUndefined: settle, onDefined: (options) => coast(change, options) });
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
            preview(Change.make({ origin: space.toLocal({ x: point.x - offset.x, y: point.y - offset.y }), delta: space.toLocal({ ...offset, w: 0 }), factor: canScale ? factor : 1, angle: canRotate ? (rotate * Math.PI) / 180 : 0 }));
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
        const panByWheel = (event: WheelEvent) => {
            const { deltaX, deltaY, deltaMode, clientX, clientY } = event;
            const { scroll = { x: FIXED, y: FIXED }, disabled = false } = latest();
            const unit = deltaMode === WheelEvent.DOM_DELTA_PAGE ? node.clientHeight : 1;
            const delta = space.toLocal({ x: -deltaX * unit, y: -deltaY * unit, w: 0 });
            const { origin, delta: previousDelta } = Option.getOrElse(MutableRef.get(pending), () => Change.make({ origin: space.toLocal({ x: clientX, y: clientY }) }));
            const isScrollable = !disabled && Option.isNone(MutableRef.get(pending)) && (RubberBand.constrain(delta.x, scroll.x) !== 0 || RubberBand.constrain(delta.y, scroll.y) !== 0);
            scrolling.pipe(
                MutableRef.updateAndGet(Option.orElseSome(() => isScrollable)),
                Option.filter(Boolean),
                Option.match({
                    onNone: Function.constVoid,
                    onSome: () => {
                        event.preventDefault();
                        preview(Change.make({ origin, delta: { x: previousDelta.x + delta.x, y: previousDelta.y + delta.y } }));
                    },
                }),
            );
        };
        const endScroll = Effect.sync(() => {
            const isScrolling = Option.contains(MutableRef.getAndSet(scrolling, Option.none()), true);
            resetPinch();
            if (isScrolling) {
                settle();
            }
        });
        const wheel = (event: WheelEvent) => {
            const { ctrlKey, metaKey, deltaX, deltaY, deltaMode, clientX, clientY } = event;
            Option.map(MutableRef.get(coasting), () => settle());
            const zoom = metaKey || latest().zoomByWheel === true;
            if (zoom && !ctrlKey && canPinch() && latest().disabled !== true) {
                event.preventDefault();
                if (!metaKey) {
                    event.stopImmediatePropagation();
                }
                node.dispatchEvent(new WheelEvent('wheel', { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey: true, cancelable: true }));
            }
            (ctrlKey || zoom ? undefined : panByWheel)?.(event);
            schedule(Effect.delay(endScroll, latest().scrollEndDelay ?? '150 millis'));
        };
        const preventNativePinch = (event: TouchEvent) => {
            if (event.cancelable && event.touches.length > 1 && canPinch() && latest().disabled !== true) {
                event.preventDefault();
            }
        };
        node.addEventListener('pointerdown', resetPinch, { signal });
        node.addEventListener('touchmove', preventNativePinch, { signal, passive: false });
        node.addEventListener('wheel', wheel, { signal, passive: false });
        node.addEventListener(
            'click',
            (event) => {
                if (event.detail > 0 && Pan.canStart(node, event, latest())) {
                    emit(Event.cases.Tapped.make({ point: space.toLocal({ x: event.clientX, y: event.clientY }), count: event.detail }));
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
