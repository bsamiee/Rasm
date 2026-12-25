import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Momentum } from '@rasm/web-motion/momentum';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { RubberBand } from '@rasm/web-motion/rubber-band';
import { Transition } from '@rasm/web-motion/transition';
import { MotionValue } from '@rasm/web-motion/value';
import { Array, Effect, Equal, MutableRef, Number, Option, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { LocaleProvider } from '#/localization';
import { PanZoomTransform } from '#/pan-zoom/transform';

// --- [VALUES] --------------------------------------------------------------------------

const LONGEST_FRAME = 100;

const LARGEST_OVERSCAN = 4;

const interactive = 'a[href], button, input, select, textarea, summary, [contenteditable], [data-pan-zoom-handle]';

const arrowDirections: Record.ReadonlyRecord<string, Point> = { ArrowLeft: Point.of(1, 0), ArrowRight: Point.of(-1, 0), ArrowUp: Point.of(0, 1), ArrowDown: Point.of(0, -1) };

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const ScaleRange = { minimum: Positive, maximum: Positive };

const PanRange = Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite) });

const Limits = Schema.TaggedUnion({ Content: {}, Region: { region: Box }, Unlimited: {} });

const Range = Schema.TaggedUnion({ Plane: ScaleRange, Fitted: ScaleRange });

const Zoom = Schema.TaggedUnion({ In: {}, Out: {}, Fit: {}, Upright: {}, To: { scale: Positive } });

const Gesture = Schema.Literals(['pan', 'scale', 'rotate', 'wheel', 'keyboard']);

const Placement = Schema.TaggedUnion({ Bounds: { box: Box, content: Schema.Literals(['magnified', 'reflowed']).pipe(Schema.withConstructorDefault(Effect.succeed('magnified' as const))) }, Point: { position: Point, anchor: Point.pipe(Schema.withConstructorDefault(Effect.succeed(Point.zero))) } });

const Motion = Schema.TaggedUnion({ Resting: {}, Dragging: { origin: PanZoomTransform, start: PanZoomTransform }, Animating: { from: PanZoomTransform, to: PanZoomTransform, progress: MotionValue, elapsed: Schema.Finite } });

const Options = Schema.Struct({
    label: Schema.NonEmptyString,
    bounds: Schema.optionalKey(Box),
    natural: Schema.optionalKey(Box.Size),
    limits: Limits.pipe(Schema.withConstructorDefault(Effect.succeed(Limits.cases.Content.make({})))),
    range: Schema.optionalKey(Range),
    fit: Schema.Struct({ margin: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))), maximum: Schema.optionalKey(Positive) }).pipe(Schema.withConstructorDefault(Effect.succeed({ margin: 0 }))),
    gestures: Schema.Array(Gesture).pipe(Schema.withConstructorDefault(Effect.succeed(['pan', 'scale', 'wheel', 'keyboard'] as const))),
    wheel: Schema.Literals(['pan', 'zoom', 'none']).pipe(Schema.withConstructorDefault(Effect.succeed('pan' as const))),
    touch: Schema.Literals(['one', 'two']).pipe(Schema.withConstructorDefault(Effect.succeed('one' as const))),
    doubleClick: Schema.optionalKey(Schema.Struct({ scale: Positive, tolerance: Positive })),
    presets: Schema.Array(Positive).pipe(Schema.withConstructorDefault(Effect.succeed([0.5, 1, 2]))),
    transform: Schema.optionalKey(PanZoomTransform),
    zoomStep: Schema.Finite.check(Schema.isGreaterThan(1)).pipe(Schema.withConstructorDefault(Effect.succeed(1.25))),
    panStep: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(40))),
    largePanStep: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(200))),
    revealMargin: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(24))),
    overscan: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(96))),
    rubberBand: Schema.optionalKey(RubberBand),
    momentum: Schema.optionalKey(Momentum.Options),
    wheelSpeed: PanZoom.Args.fields.wheelSpeed,
    transition: Transition.pipe(Schema.withConstructorDefault(Effect.sync(() => Transition.spring('260 millis')))),
    disabled: Schema.optionalKey(Schema.Boolean),
});

const Message = UiSchema.TaggedEnum({
    Gestured: { event: PanZoom.Event },
    Ticked: { delta: Schema.Finite },
    Resized: { size: Box.Size },
    Panned: { delta: Point },
    Zoomed: { zoom: Zoom },
    DoubleClicked: { position: Point },
    Focused: { center: Point, size: Box.Size },
    TransformChanged: { transform: PanZoomTransform },
    Centered: { center: Point },
    AutoPanned: { velocity: Point },
    Pinned: { ids: Schema.Array(Schema.String) },
    PressedEscape: {},
    PressedPointer: {},
    OptionsChanged: {},
    ReducedMotionChanged: { isReduced: Schema.Boolean },
});

const Events = UiSchema.TaggedEnum({ Changed: { transform: PanZoomTransform } });

const Model = Schema.Struct({ transform: PanZoomTransform, reportedTransform: PanZoomTransform, motion: Motion, viewport: Box.Size, autoPanVelocity: Point, isMotionReduced: Schema.Boolean, renderedBounds: Schema.Option(Box), pinnedIds: Schema.Array(Schema.String) });

type State = typeof Model.Type;

type Props = typeof Options.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const level = (scale: number, format: Format) => format.number(scale, { style: 'percent', maximumFractionDigits: 0 });

const messages = translate('en', { level, zoomIn: 'Zoom in', zoomOut: 'Zoom out', fit: 'Show all', upright: 'Turn upright' }, { ar: { level, zoomIn: 'تكبير', zoomOut: 'تصغير', fit: 'عرض الكل', upright: 'إعادة الاتجاه' }, fa: { level, zoomIn: 'بزرگ‌نمایی', zoomOut: 'کوچک‌نمایی', fit: 'نمایش همه', upright: 'راست کردن' } });

const restingMotion = Motion.cases.Resting.make({});

// --- [LIMITS]

const naturalScale = ({ bounds, natural }: Props): number => (bounds === undefined || natural === undefined ? 1 : natural.width / bounds.width);

const isMeasured = ({ width, height }: State['viewport']): boolean => width > 0 && height > 0;

const fitContent = (props: Props, viewport: State['viewport'], angle = 0): Option.Option<PanZoomTransform> =>
    Option.map(
        Option.filter(Option.fromUndefinedOr(props.bounds), () => isMeasured(viewport)),
        (bounds) => PanZoomTransform.fit(bounds, viewport, { angle, margin: props.fit.margin, maximum: props.fit.maximum ?? naturalScale(props) }),
    );

const getLimits = (props: Props, { viewport, transform }: Pick<State, 'viewport' | 'transform'>) => {
    const { bounds, limits, natural, range = bounds === undefined ? Range.cases.Plane.make({ minimum: 0.1, maximum: 8 }) : Range.cases.Fitted.make({ minimum: 1, maximum: 4 }) } = props;
    const fittedTransform = fitContent(props, viewport, transform.angle);
    const fittedScale = Option.match(fittedTransform, { onNone: () => 1, onSome: ({ scale }) => scale });
    const unit = Range.guards.Fitted(range) ? fittedScale : 1;
    const region = Option.filter(Limits.match(limits, { Content: () => Option.fromUndefinedOr(bounds), Region: (limit) => Option.some(limit.region), Unlimited: () => Option.none<Box>() }), () => isMeasured(viewport));
    const clampScale = (scale: number) => Number.clamp(scale, { minimum: range.minimum * unit, maximum: Math.max(range.maximum * unit, natural === undefined ? 0 : naturalScale(props)) });
    const clamp = (requestedTransform: PanZoomTransform) => {
        const clampedTransform = requestedTransform.zoom(clampScale(requestedTransform.scale)).clamp(region, viewport);
        const isWhole = (whole: PanZoomTransform) => Math.abs(clampedTransform.scale / whole.scale - 1) < 1e-6 && Point.distance(clampedTransform.toOffset(whole.center), Point.zero) < 1e-3;
        return Option.getOrElse(Option.filter(fittedTransform, isWhole), () => clampedTransform);
    };
    return { fittedTransform, fittedScale, region, clampScale, clamp };
};

const zoomTransform = (props: Props, state: Pick<State, 'viewport' | 'transform'>, zoom: typeof Zoom.Type): PanZoomTransform => {
    const { transform, viewport } = state;
    const { clampScale, clamp } = getLimits(props, state);
    return clamp(
        Zoom.match(zoom, {
            In: () => transform.zoom(clampScale(transform.scale * props.zoomStep)),
            Out: () => transform.zoom(clampScale(transform.scale / props.zoomStep)),
            Fit: () => Option.getOrElse(fitContent(props, viewport), () => PanZoomTransform.make({ center: props.bounds?.center ?? Point.zero })),
            Upright: () => transform.zoom(transform.scale, { angle: 0 }),
            To: ({ scale }) => transform.zoom(clampScale(scale * naturalScale(props))),
        }),
    );
};

// --- [TRANSITIONS]

const stopMotion = (state: State, transform: PanZoomTransform): State => ({ ...state, transform, motion: restingMotion });

const animate = (state: State, to: PanZoomTransform, { transition }: Props, isAnimated: boolean): State => {
    const { transform, motion } = state;
    const growth = Math.log(to.scale / transform.scale);
    const speed = Motion.matchOrElse(motion, { Animating: (previous) => previous.progress.sample(previous.elapsed).velocity * Math.log(previous.to.scale / previous.from.scale) }, () => 0);
    const progress = MotionValue.make({ from: 0, to: 1, velocity: Option.getOrElse(Number.divide(speed, growth), () => 0), startTime: 0, transition });
    return isAnimated && !Equal.equals(to, transform) ? { ...state, motion: Motion.cases.Animating.make({ from: transform, to, progress, elapsed: 0 }) } : stopMotion(state, to);
};

const drag = (state: State, { origin, delta, factor, angle }: typeof PanZoom.Change.Type, props: Props): State => {
    const { viewport, transform, motion } = state;
    const { clampScale, region } = getLimits(props, state);
    const dragging = Motion.matchOrElse(motion, { Dragging: Struct.pick(['origin', 'start']) }, () => ({ origin: transform, start: transform.withoutResistance(region, viewport, props.rubberBand) }));
    const { start } = dragging;
    const offset = Point.subtract(origin, Point.of(viewport.width / 2, viewport.height / 2));
    const scale = props.gestures.includes('scale') ? clampScale(start.scale * factor) : start.scale;
    const draggedTransform = PanZoomTransform.fromAnchor(start.toPlane(offset), Point.add(offset, delta), { scale, angle: start.angle + angle });
    return { ...state, transform: draggedTransform.clamp(region, viewport, props.rubberBand), motion: Motion.cases.Dragging.make(dragging) };
};

const tick = (state: State, delta: number, props: Props): State => {
    const { clamp } = getLimits(props, state);
    return Motion.match(state.motion, {
        Resting: () => ({ ...state, transform: clamp(state.transform.pan(Point.scale(state.autoPanVelocity, -delta / 1000))) }),
        Dragging: () => state,
        Animating: ({ from, to, progress, ...animating }) => {
            const elapsed = animating.elapsed + delta;
            const { value, settled } = progress.sample(elapsed);
            return settled ? stopMotion(state, to) : { ...state, transform: from.interpolate(to, value), motion: Motion.cases.Animating.make({ from, to, progress, elapsed }) };
        },
    });
};

const relayout = (state: State, props: Props): State => {
    const { transform, viewport, motion } = state;
    const refittedTransform = transform.isFitted ? Option.getOrElse(fitContent(props, viewport, transform.angle), () => transform) : getLimits(props, state).clamp(transform);
    return Motion.guards.Resting(motion) ? { ...state, transform: refittedTransform, reportedTransform: refittedTransform } : state;
};

const reduce = (state: State, message: typeof Message.Type, props: Props, isAnimated: boolean): State => {
    const { transform, motion, viewport } = state;
    const { clamp, clampScale, fittedTransform, fittedScale } = getLimits(props, state);
    const isDragging = Motion.guards.Dragging(motion);
    const isAnimating = Motion.guards.Animating(motion);
    const destination = Motion.matchOrElse(motion, { Animating: ({ to }) => to }, () => transform);
    return Message.match(message, {
        Gestured: ({ event }) =>
            PanZoom.Event.match(event, {
                Tapped: () => state,
                Previewed: ({ change }) => drag(state, change, props),
                Committed: ({ change }) => {
                    const draggedTransform = drag(state, change, props);
                    return animate({ ...draggedTransform, motion: restingMotion }, getLimits(props, draggedTransform).clamp(draggedTransform.transform), props, isAnimated);
                },
                Cancelled: () => (isDragging ? animate(state, motion.origin, props, isAnimated) : state),
            }),
        Ticked: ({ delta }) => tick(state, delta, props),
        Resized: ({ size }) => relayout({ ...state, viewport: size }, props),
        OptionsChanged: () => relayout(state, props),
        Panned: ({ delta }) => (isDragging ? state : stopMotion(state, clamp(transform.pan(delta)))),
        Zoomed: ({ zoom }) => (isDragging ? state : animate(state, zoomTransform(props, { viewport, transform: destination }, zoom), props, isAnimated)),
        DoubleClicked: ({ position }) => {
            const { scale = 1, tolerance = 1 } = props.doubleClick ?? {};
            const origin = Point.subtract(position, Point.of(viewport.width / 2, viewport.height / 2));
            const target = Option.getOrElse(
                Option.filter(fittedTransform, () => transform.scale > fittedScale * tolerance),
                () => clamp(transform.zoom(clampScale(fittedScale * scale), { origin })),
            );
            return props.doubleClick === undefined ? state : animate(state, target, props, isAnimated);
        },
        Focused: ({ center, size }) => {
            const box = Box.around(destination.toMatrix(viewport).apply(center), size.width * destination.scale, size.height * destination.scale);
            return isDragging ? state : animate(state, clamp(destination.reveal(box, viewport, props.revealMargin)), props, isAnimated);
        },
        TransformChanged: ({ transform: next }) => {
            const target = next.isFitted ? Option.getOrElse(fitContent(props, viewport, next.angle), () => next) : clamp(next);
            return isDragging || Equal.equals(next, state.reportedTransform) ? state : { ...animate(state, target, props, isAnimated && isMeasured(viewport)), reportedTransform: next };
        },
        Centered: ({ center }) => stopMotion(state, clamp(PanZoomTransform.make({ ...transform, center, isFitted: false }))),
        AutoPanned: ({ velocity }) => ({ ...state, autoPanVelocity: velocity }),
        Pinned: ({ ids }) => ({ ...state, pinnedIds: ids }),
        PressedEscape: () =>
            isAnimating
                ? stopMotion(state, clamp(transform))
                : animate(
                      state,
                      Option.getOrElse(fittedTransform, () => transform),
                      props,
                      isAnimated,
                  ),
        PressedPointer: () => (isAnimating ? stopMotion(state, clamp(transform)) : state),
        ReducedMotionChanged: ({ isReduced }) => ({ ...state, isMotionReduced: isReduced }),
    });
};

const overscanBounds = ({ transform, viewport, renderedBounds }: State, overscan: number): Option.Option<Box> => {
    const overscannedBounds = transform.visibleBounds(viewport, overscan);
    return Option.orElse(
        Option.filter(renderedBounds, (bounds) => bounds.containsBox(transform.visibleBounds(viewport)) && bounds.area <= LARGEST_OVERSCAN * overscannedBounds.area),
        () => (isMeasured(viewport) ? Option.some(overscannedBounds) : Option.none()),
    );
};

// --- [GESTURES]

const canPan = (delta: number, { minimum = -Infinity, maximum = Infinity }: typeof PanRange.Type) => delta === 0 || (delta > 0 ? maximum > 0 : minimum < 0);

const canPanToward = ({ x, y }: Point, range: { readonly x: typeof PanRange.Type; readonly y: typeof PanRange.Type }) => canPan(x, range.x) && canPan(y, range.y);

const Viewport = Mount.makeStream('PanZoomArea', { args: { gesture: PanZoom.Args, isWheelZoom: Schema.Boolean, panRange: Schema.Struct({ x: PanRange, y: PanRange }), panStep: Schema.Finite, largePanStep: Schema.Finite } }, (node: HTMLElement, initial, changes) => {
    const latest = MutableRef.make(initial);
    const toLocal = (clientX: number, clientY: number) => {
        const { left, top } = node.getBoundingClientRect();
        return Point.of(clientX - left, clientY - top);
    };
    const readArrow = (event: KeyboardEvent) => {
        const { panRange, panStep, largePanStep } = MutableRef.get(latest);
        return Record.get(arrowDirections, event.key).pipe(
            Option.filter((direction) => event.target === node && !event.defaultPrevented && !event.ctrlKey && !event.metaKey && !event.altKey && canPanToward(direction, panRange)),
            Option.map((direction) => {
                event.preventDefault();
                return Message.Panned({ delta: Point.scale(direction, event.shiftKey ? largePanStep : panStep) });
            }),
        );
    };
    const readDoubleClick = ({ target, clientX, clientY }: MouseEvent) => (target instanceof Element && target.closest(interactive) === null && node.ownerDocument.getSelection()?.isCollapsed !== false ? Option.some(Message.DoubleClicked({ position: toLocal(clientX, clientY) })) : Option.none());
    const zoomByWheel = (event: WheelEvent) => {
        const { deltaX, deltaY, deltaMode, clientX, clientY } = event;
        if (MutableRef.get(latest).isWheelZoom && !event.ctrlKey && !event.metaKey) {
            event.preventDefault();
            event.stopImmediatePropagation();
            node.dispatchEvent(new WheelEvent('wheel', { deltaX, deltaY, deltaMode, clientX, clientY, ctrlKey: true, cancelable: true }));
        }
    };
    const readFocus = ({ target }: FocusEvent) =>
        Option.gen(function* () {
            const element = yield* Option.liftPredicate(target, (focused): focused is HTMLElement => focused instanceof HTMLElement && focused.matches(':focus-visible'));
            const plane = yield* Option.fromNullOr(element.closest<HTMLElement>('[data-pan-zoom-plane]'));
            const { x, y, width, height } = element.getBoundingClientRect();
            const toPlane = new CoordinateSpace(plane).fromClient();
            const center = toPlane.transformPoint({ x: x + width / 2, y: y + height / 2 });
            const scale = Math.hypot(toPlane.a, toPlane.b);
            return Message.Focused({ center: Point.of(center.x, center.y), size: { width: width * scale, height: height * scale } });
        });
    return Stream.callback<typeof Message.Type>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const send = (message: typeof Message.Type) => {
                Queue.offerUnsafe(queue, message);
            };
            const sendEach = (messageStream: Stream.Stream<typeof Message.Type>) =>
                Effect.forkScoped(
                    Stream.runForEach(messageStream, (message) => Effect.sync(() => send(message))),
                    { startImmediately: true },
                );
            node.addEventListener('wheel', zoomByWheel, { signal });
            node.addEventListener('pointerdown', () => send(Message.PressedPointer()), { signal });
            node.addEventListener(
                'keydown',
                (event) => {
                    Option.map(readArrow(event), send);
                },
                { signal },
            );
            node.addEventListener(
                'dblclick',
                (event) => {
                    Option.map(readDoubleClick(event), send);
                },
                { signal },
            );
            node.addEventListener(
                'focusin',
                (event) => {
                    Option.map(readFocus(event), send);
                },
                { signal },
            );
            send(Message.Resized({ size: { width: node.clientWidth, height: node.clientHeight } }));
            yield* sendEach(Stream.map(HtmlMount.size(node), (size) => Message.Resized({ size })));
            yield* sendEach(
                changes.pipe(
                    Stream.tap((next) => Effect.sync(() => MutableRef.set(latest, next))),
                    Stream.map(Struct.get('gesture')),
                    Stream.changesWith(Schema.toEquivalence(PanZoom.Args)),
                    (gestures) => PanZoom.stream(node, initial.gesture, gestures),
                    Stream.map((event) => Message.Gestured({ event })),
                ),
            );
        }),
    );
});

// --- [COMPONENT]

const Shared = Schema.Struct({ transform: PanZoomTransform, viewport: Box.Size });

const Key = Component.sharedKey({ name: 'PanZoomArea', schema: Shared, message: Message, receives: ['Centered', 'AutoPanned', 'Pinned'] });

const place = Placement.match({
    Bounds: ({ box: { x, y, width, height }, content }): Html.Attributes => ({
        'data-pan-zoom-item': content,
        style: {
            magnified: `inset:0 auto auto 0;inline-size:${width}px;block-size:${height}px;transform:translate(${x}px,${y}px)`,
            reflowed: `inset:0 auto auto 0;inline-size:calc(${width}px*var(--pan-zoom-scale));block-size:calc(${height}px*var(--pan-zoom-scale));transform:translate(${x}px,${y}px) scale(calc(1/var(--pan-zoom-scale)))`,
        }[content],
    }),
    Point: ({ position, anchor }): Html.Attributes => ({
        'data-pan-zoom-item': 'point',
        style: `inset:0 auto auto 0;inline-size:max-content;transform:translate(${position.x}px,${position.y}px) rotate(calc(-1*var(--pan-zoom-angle))) scale(calc(1/var(--pan-zoom-scale))) translate(${-100 * anchor.x}%,${-100 * anchor.y}%)`,
    }),
});

const PanZoomArea = Object.assign(
    Html.component({
        name: 'PanZoomArea',
        props: Options,
        model: Model,
        message: Message,
        events: Events,
        shares: { key: Key, schema: Shared, receives: ['Centered', 'AutoPanned', 'Pinned'], value: ({ model }) => Struct.pick(model, ['transform', 'viewport']) },
        reads: { motion: { provider: MotionPolicy, optional: true }, locale: { provider: LocaleProvider, optional: true } },
    }).make({
        init: ({ props: { bounds, transform = PanZoomTransform.make({ center: bounds?.center ?? Point.zero, isFitted: bounds !== undefined }) } }) => ({
            transform,
            reportedTransform: transform,
            motion: restingMotion,
            viewport: { width: 0, height: 0 },
            autoPanVelocity: Point.zero,
            isMotionReduced: false,
            renderedBounds: Option.none(),
            pinnedIds: [],
        }),
        onPropsChange: ({ transform }, previous) => (transform !== undefined && !Equal.equals(transform, previous.transform) ? Message.TransformChanged({ transform }) : Message.OptionsChanged()),
        subscriptions: ({ model: { motion, autoPanVelocity } }) => [
            (Motion.guards.Animating(motion) || Point.distance(autoPanVelocity, Point.zero) > 0) && HtmlSubscription.onAnimationFrame((delta) => Message.Ticked({ delta: Number.min(delta, LONGEST_FRAME) })),
            HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (isReduced) => Message.ReducedMotionChanged({ isReduced })),
        ],
        update: ($, message) => {
            const reduced = reduce($.model, message, $.props, !$.model.isMotionReduced && ($.reads.motion ?? 'system') === 'system');
            const next = { ...reduced, renderedBounds: overscanBounds(reduced, $.props.overscan) };
            const { transform, motion, autoPanVelocity, reportedTransform } = next;
            const hasChanged = Motion.guards.Resting(motion) && Point.distance(autoPanVelocity, Point.zero) === 0 && !Equal.equals(transform, reportedTransform);
            return hasChanged ? $.set({ ...next, reportedTransform: transform }).emit(Events.Changed({ transform })) : $.set(next);
        },
        parts: (p, state) => {
            const { label, bounds, fit, gestures, wheel, wheelSpeed, touch, presets, panStep, largePanStep, doubleClick, momentum, disabled = false } = p.props;
            const { transform, viewport, motion, renderedBounds, pinnedIds } = state;
            const { region, fittedTransform, clampScale } = getLimits(p.props, state);
            const text = messages(p.reads.locale);
            const isResting = Motion.guards.Resting(motion);
            const isAllowed = (gesture: typeof Gesture.Type) => !disabled && gestures.includes(gesture);
            const panRange = Option.match(region, { onNone: () => ({ x: {}, y: {} }), onSome: (box) => (Motion.guards.Dragging(motion) ? motion.start : transform).panRange(box, viewport) });
            const isPannable = isAllowed('pan') && isMeasured(viewport) && Object.values(arrowDirections).some((direction) => canPanToward(direction, panRange));
            const { In, Out, Fit, Upright, To } = Zoom.cases;
            const action = (id: string, name: string, zoom: typeof Zoom.Type, shortcut?: string) => {
                const isDisabled = disabled || Equal.equals(zoomTransform(p.props, state, zoom), transform);
                return {
                    id,
                    label: name,
                    disabled: isDisabled,
                    part: p.part('button', (b) => b.attrs({ type: 'button', 'aria-label': name, 'aria-disabled': isDisabled ? 'true' : undefined, 'aria-keyshortcuts': shortcut, 'aria-controls': p.id('frame') }).on('click', () => (isDisabled ? undefined : Message.Zoomed({ zoom })))),
                };
            };
            const zoomKeys = isAllowed('scale')
                ? [...['+', '='].map((key) => ({ key, repeat: true, message: Message.Zoomed({ zoom: In.make({}) }) })), { key: '-', repeat: true, message: Message.Zoomed({ zoom: Out.make({}) }) }, ...['0', '۰', '٠'].map((key) => ({ key, message: Message.Zoomed({ zoom: Fit.make({}) }) }))]
                : [];
            const rotateKeys = isAllowed('rotate') ? [{ key: 'R', shift: true, message: Message.Zoomed({ zoom: Upright.make({}) }) }] : [];
            const escapeKeys = Motion.guards.Animating(motion) || (doubleClick !== undefined && !transform.isFitted && Option.isSome(fittedTransform)) ? [{ key: 'Escape', message: Message.PressedEscape() }] : [];
            const { width, height } = (bounds ?? Box.zero).transform(Transform.rotate(transform.angle));
            return {
                transform,
                level: text.level(transform.scale / naturalScale(p.props)),
                renderedBounds,
                pinnedIds,
                frame: p.part('div', (b) => {
                    const frame = b
                        .attrs({ id: p.id('frame'), role: 'group', 'aria-label': label, tabindex: isAllowed('keyboard') ? '0' : undefined, 'data-pan-zoom-area': '', 'data-pannable': isPannable ? '' : undefined, 'data-moving': isResting ? undefined : '', 'data-disabled': disabled ? '' : undefined })
                        .onMount(
                            Viewport({
                                gesture: {
                                    disabled,
                                    pan: isPannable || Motion.guards.Dragging(motion),
                                    scale: isAllowed('scale'),
                                    rotate: isAllowed('rotate'),
                                    ignore: interactive,
                                    ...(touch === 'two' && { pointerTypes: ['mouse', 'pen'] as const }),
                                    ...(isAllowed('wheel') && wheel === 'pan' && { scroll: panRange }),
                                    ...(momentum !== undefined && { momentum }),
                                    ...(wheelSpeed !== undefined && { wheelSpeed }),
                                },
                                isWheelZoom: isAllowed('wheel') && wheel === 'zoom',
                                panRange,
                                panStep,
                                largePanStep,
                            }),
                        );
                    return isAllowed('keyboard') ? frame.on('keydown', HtmlKeyboard.shortcuts([...escapeKeys, ...zoomKeys, ...rotateKeys]), { preventDefault: true }) : frame;
                }),
                plane: p.part('div', (b) =>
                    b
                        .attr('data-pan-zoom-plane', '')
                        .style({
                            '--pan-zoom-angle': `${transform.angle}rad`,
                            '--pan-zoom-scale': `${transform.scale}`,
                            ...(transform.isFitted && isResting && bounds !== undefined && { '--pan-zoom-scale': `min(${fit.maximum ?? naturalScale(p.props)},(100cqw - ${2 * fit.margin}px)/${width}px,(100cqh - ${2 * fit.margin}px)/${height}px)` }),
                            transform: `rotate(${transform.angle}rad) scale(var(--pan-zoom-scale)) translate(${-transform.center.x}px,${-transform.center.y}px)`,
                        }),
                ),
                content: p.part('div', (b) => b.attrs(bounds === undefined ? {} : place(Placement.cases.Bounds.make({ box: bounds })))),
                actions: {
                    in: action('zoom-in', text.zoomIn, In.make({}), '+'),
                    out: action('zoom-out', text.zoomOut, Out.make({}), '-'),
                    fit: action('zoom-fit', text.fit, Fit.make({}), '0'),
                    upright: action('zoom-upright', text.upright, Upright.make({}), 'Shift+R'),
                    presets: Array.map(
                        presets.filter((scale) => clampScale(scale * naturalScale(p.props)) === scale * naturalScale(p.props)),
                        (scale) => action(`zoom-${scale}`, text.level(scale), To.make({ scale })),
                    ),
                },
            };
        },
    }),
    { Options, Message, Events, Placement, Limits, Range, Zoom, Key, place },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoomArea };
