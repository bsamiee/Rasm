import { Data, Effect, HashSet, Number, Option, Queue, Record, Ref, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema, View } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { Toolbar, ToolbarProps } from 'effect/ui/kit';
import { addPinchListeners, motionValue, PanSession } from 'motion-dom';
import { Resize } from '#/interaction/resize';
import { Messages } from '#/messages';

// --- [TYPES] ---------------------------------------------------------------------------

type RawGesture = Data.TaggedEnum<{
    readonly PinchStarted: object;
    readonly PinchMoved: { readonly factor: number; readonly point: Point };
    readonly PinchEnded: { readonly factor: number; readonly point: Point };
    readonly PointerDown: { readonly event: PointerEvent };
    readonly PointerReleased: { readonly pointerId: number };
    readonly PanMoved: { readonly session: PanSession; readonly delta: Point; readonly offset: Point };
    readonly PanEnded: { readonly session: PanSession; readonly offset: Point };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOOLBAR_ITEMS = [{ value: 'zoom-out' }, { value: 'reset' }, { value: 'zoom-in' }] as const;

const WHEEL_SCALE_UNIT = 100;

// --- [MODELS] --------------------------------------------------------------------------

const RawGesture = Data.taggedEnum<RawGesture>();

class Point extends Schema.Opaque<Point>()(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite, frame: Resize.Size, content: Resize.Size })) {}

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        step: Schema.Finite.check(Schema.isGreaterThan(1)),
        wheel: Schema.Finite.check(Schema.isGreaterThan(0)),
        bounds: Schema.Struct({ minimum: Schema.Finite.check(Schema.isGreaterThan(0)), maximum: Schema.Finite }),
        keys: Schema.Boolean,
        toolbar: Schema.optionalKey(Schema.Struct({ orientation: ToolbarProps.fields.orientation, loopFocus: ToolbarProps.fields.loopFocus })),
    }),
) {}

const Action = UiSchema.TaggedEnum({
    Pan: { delta: Point },
    Scale: { factor: Schema.Finite, origin: Point },
    Reset: {},
    Measured: { box: Schema.Literals(['frame', 'content']), size: Resize.Size },
});

const Events = UiSchema.TaggedEnum({ Changed: { scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const room = ({ scale, content, frame }: State) => ({
    x: Number.max(0, scale * content.width - frame.width) / 2,
    y: Number.max(0, scale * content.height - frame.height) / 2,
});

const clamp = (s: State, l = room(s)) => State.make({ ...s, x: Number.clamp(s.x, { minimum: -l.x, maximum: l.x }), y: Number.clamp(s.y, { minimum: -l.y, maximum: l.y }) });

const apply = (m: State, action: typeof Action.Type, bounds: Options['bounds']): State =>
    Action.match(action, {
        Pan: ({ delta }) => clamp(State.make({ ...m, x: m.x + delta.x, y: m.y + delta.y })),
        Scale: ({ factor, origin }) => {
            const scale = Number.clamp(m.scale * factor, bounds);
            return clamp(
                State.make({
                    ...m,
                    scale,
                    x: origin.x - m.frame.width / 2 - (scale / m.scale) * (origin.x - m.frame.width / 2 - m.x),
                    y: origin.y - m.frame.height / 2 - (scale / m.scale) * (origin.y - m.frame.height / 2 - m.y),
                }),
            );
        },
        Reset: () => clamp(State.make({ ...m, scale: Number.clamp(1, bounds), x: 0, y: 0 })),
        Measured: ({ box, size }) => clamp(State.make({ ...m, [box]: size })),
    });

const transform = ({ x, y, scale }: Pick<State, 'x' | 'y' | 'scale'>) => `translate3d(${x}px, ${y}px, 0) scale(${scale})`;

const scaleAt = (node: HTMLElement, factor: number, x: number, y: number, r = node.getBoundingClientRect()) => Action.Scale({ factor, origin: Point.make({ x: x - r.left, y: y - r.top }) });

const gestures = (node: HTMLElement, { wheel, onPreview }: Pick<Options, 'wheel'> & { readonly onPreview?: ((action: Option.Option<typeof Action.Type>) => Effect.Effect<void>) | undefined }): Stream.Stream<typeof Action.Type> =>
    Stream.callback<typeof Action.Type>((out) =>
        Effect.gen(function* () {
            const panRef = yield* Ref.make<Option.Option<PanSession>>(Option.none());
            const pinchingRef = yield* Ref.make(false);
            const touchesRef = yield* Ref.make(HashSet.empty<number>());
            const panEvents = yield* Effect.acquireRelease(Queue.make<RawGesture>(), Queue.shutdown);
            const resetPreview = onPreview === undefined ? Effect.void : onPreview(Option.none());
            const cancelPan = Ref.getAndSet(panRef, Option.none()).pipe(
                Effect.flatMap(
                    Option.match({
                        onNone: () => Effect.void,
                        onSome: (session) =>
                            Effect.sync(() => {
                                session.end();
                            }).pipe(Effect.andThen(resetPreview)),
                    }),
                ),
            );
            yield* Effect.addFinalizer(() => cancelPan);
            const view = Option.fromNullishOr(node.ownerDocument.defaultView);
            const pointerReleases = Option.match(view, {
                onNone: () => Stream.empty,
                onSome: (win) => Stream.merge(Stream.fromEventListener<PointerEvent>(win, 'pointerup'), Stream.fromEventListener<PointerEvent>(win, 'pointercancel')).pipe(Stream.map(({ pointerId }) => RawGesture.PointerReleased({ pointerId }))),
            });
            const incoming = Stream.mergeAll(
                [
                    Stream.callback<RawGesture>((queue) =>
                        Effect.acquireRelease(
                            Effect.sync(() =>
                                addPinchListeners(
                                    node,
                                    () => [motionValue(1), motionValue(0), motionValue(0), motionValue(0)],
                                    () => ({ rotate: false, pan: false, elastic: 0 }),
                                    (_element, startEvent) => {
                                        const isWheel = startEvent.type === 'wheel';
                                        const scaleFactor = (scale: number) => (isWheel ? scale ** (wheel * WHEEL_SCALE_UNIT) : scale);
                                        Queue.offerUnsafe(queue, RawGesture.PinchStarted());
                                        return {
                                            onPinch: (_event, { scale, point }) => {
                                                Queue.offerUnsafe(queue, RawGesture.PinchMoved({ factor: scale > 0 ? scaleFactor(scale) : 0, point: Point.make(point) }));
                                            },
                                            onComplete: (_event, { scale, point }) => {
                                                Queue.offerUnsafe(queue, RawGesture.PinchEnded({ factor: scale > 0 ? scaleFactor(scale) : 1, point: Point.make(point) }));
                                            },
                                        };
                                    },
                                ),
                            ),
                            (stop) => Effect.sync(stop),
                        ),
                    ),
                    Stream.fromEventListener<PointerEvent>(node, 'pointerdown').pipe(Stream.map((event) => RawGesture.PointerDown({ event }))),
                    pointerReleases,
                    Stream.fromQueue(panEvents),
                ],
                { concurrency: 'unbounded' },
            );
            yield* Stream.runForEach(
                incoming,
                RawGesture.$match({
                    PinchStarted: () => Ref.set(pinchingRef, true).pipe(Effect.andThen(cancelPan)),
                    PinchMoved: ({ factor, point }) => (onPreview === undefined || factor <= 0 ? Effect.void : onPreview(Option.some(scaleAt(node, factor, point.x, point.y)))),
                    PinchEnded: ({ factor, point }) => Ref.set(pinchingRef, false).pipe(Effect.andThen(factor > 0 && factor !== 1 ? Queue.offer(out, scaleAt(node, factor, point.x, point.y)).pipe(Effect.asVoid) : resetPreview)),
                    PointerDown: Effect.fnUntraced(function* ({ event }) {
                        if (event.pointerType !== 'mouse') {
                            yield* Ref.update(touchesRef, HashSet.add(event.pointerId));
                        }
                        const pinching = yield* Ref.get(pinchingRef);
                        const touches = yield* Ref.get(touchesRef);
                        if (pinching || HashSet.size(touches) > 1 || !event.isPrimary || event.button !== 0) {
                            return;
                        }
                        yield* cancelPan;
                        const session: PanSession = new PanSession(
                            event,
                            {
                                onMove: (_e, { delta, offset }) => {
                                    Queue.offerUnsafe(panEvents, RawGesture.PanMoved({ session, delta: Point.make(delta), offset: Point.make(offset) }));
                                },
                                onEnd: (_e, { offset }) => {
                                    Queue.offerUnsafe(panEvents, RawGesture.PanEnded({ session, offset: Point.make(offset) }));
                                },
                            },
                            { element: node, distanceThreshold: 1, ...Option.match(view, { onNone: () => ({}), onSome: (contextWindow) => ({ contextWindow }) }) },
                        );
                        yield* Ref.set(panRef, Option.some(session));
                    }),
                    PointerReleased: ({ pointerId }) => Ref.update(touchesRef, HashSet.remove(pointerId)),
                    PanMoved: ({ session, delta, offset }) => {
                        const emitDelta = delta.x === 0 && delta.y === 0 ? Effect.void : Queue.offer(out, Action.Pan({ delta })).pipe(Effect.asVoid);
                        const step = onPreview === undefined ? emitDelta : onPreview(Option.some(Action.Pan({ delta: offset })));
                        return Ref.get(panRef).pipe(Effect.flatMap((active) => (Option.exists(active, (current) => current === session) ? step : Effect.void)));
                    },
                    PanEnded: ({ session, offset }) => {
                        const finish = onPreview !== undefined && (offset.x !== 0 || offset.y !== 0) ? Queue.offer(out, Action.Pan({ delta: offset })).pipe(Effect.asVoid) : resetPreview;
                        return Ref.get(panRef).pipe(Effect.flatMap((active) => (Option.exists(active, (current) => current === session) ? Ref.set(panRef, Option.none()).pipe(Effect.andThen(finish)) : Effect.void)));
                    },
                }),
            ).pipe(Effect.forkScoped);
        }),
    );

const Frame = Mount.makeStream('ViewportFrame', { args: { wheel: Options.fields.wheel, bounds: Options.fields.bounds, state: State } }, (node: HTMLElement, initial, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const surface = Option.fromNullOr(node.querySelector<HTMLElement>('[data-viewport-surface]'));
            const latest = yield* Ref.make(initial);
            yield* Stream.runForEach(changes, (next) => Ref.set(latest, next)).pipe(Effect.forkScoped);
            const onPreview = Option.match(surface, {
                onNone: () => undefined,
                onSome: (el) => (action: Option.Option<typeof Action.Type>) =>
                    Ref.get(latest).pipe(
                        Effect.flatMap(({ state, bounds }) =>
                            Effect.sync(() => {
                                const projected = Option.match(action, { onNone: () => state, onSome: (pending) => apply(state, pending, bounds) });
                                el.style.setProperty('transform', transform(projected));
                            }),
                        ),
                    ),
            });
            return Stream.merge(
                changes.pipe(
                    Stream.map(Struct.get('wheel')),
                    Stream.changes,
                    Stream.switchMap((wheel) => gestures(node, { wheel, onPreview })),
                ),
                Resize.observe(node).pipe(Stream.map((size) => Action.Measured({ box: 'frame', size }))),
            );
        }),
    ),
);

const Surface = Mount.makeStream('ViewportSurface', {}, (node: HTMLElement) => Resize.observe(node).pipe(Stream.map((size) => Action.Measured({ box: 'content', size }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Viewport = Object.assign(
    Html.component({ name: 'Viewport', props: Options, model: State, message: Action, events: Events, reads: { locale: { provider: Messages.Locale, optional: true } } }).make({
        init: ($) => State.make({ scale: Number.clamp(1, $.props.bounds), x: 0, y: 0, frame: Resize.Size.make({ width: 0, height: 0 }), content: Resize.Size.make({ width: 0, height: 0 }) }),
        update: ($, action) => {
            const next = apply($.model, action, $.props.bounds);
            return next.scale === $.model.scale && next.x === $.model.x && next.y === $.model.y ? next : $.set(next).emit(Events.Changed({ scale: next.scale, x: next.x, y: next.y }));
        },
        parts: (p, model) => {
            const { step, wheel, bounds, keys, toolbar } = p.props;
            const { width, height } = model.frame;
            const messages = Messages.builtin(p.reads.locale);
            const limits = room(model);
            const zoom = (factor: number) => Action.Scale({ factor, origin: Point.make({ x: width / 2, y: height / 2 }) });
            const pan = (ok: boolean, [a, b]: readonly [string, string], [x, y]: readonly [number, number]) => (ok ? [a, b].map((key, i) => ({ key, repeat: true, message: Action.Pan({ delta: Point.make({ x: x * (1 - 2 * i) * (1 - 1 / step), y: y * (1 - 2 * i) * (1 - 1 / step) }) }) })) : []);
            const shortcuts = [...Record.collect({ '+': step, '=': step, '-': 1 / step }, (key, f) => ({ key, repeat: true, message: zoom(f) })), { key: '0', message: Action.Reset() }, ...pan(limits.x > 0, ['ArrowLeft', 'ArrowRight'], [width, 0]), ...pan(limits.y > 0, ['ArrowUp', 'ArrowDown'], [0, height])];
            return p.child(Toolbar, {
                props: { items: TOOLBAR_ITEMS, orientation: toolbar?.orientation, loopFocus: toolbar?.loopFocus },
                parts: (tb) => {
                    const control = (value: (typeof TOOLBAR_ITEMS)[number]['value'], message: typeof Action.Type) => {
                        const own = p.part('button', (b) => b.attr('aria-controls', p.id('frame')).on('click', message));
                        return View.wrapPart(tb.button, <B extends Parameters<typeof tb.button>[0]['element']>(element: B) => own(tb.button({ element, value })));
                    };
                    return {
                        scale: model.scale,
                        labels: { zoom: messages.zoom, zoomIn: messages.zoomIn, zoomOut: messages.zoomOut, reset: messages.zoomReset },
                        frame: p.part('div', (b) => {
                            const own = b.attrs({ id: p.id('frame'), tabindex: keys ? '0' : undefined, 'data-viewport': '', 'data-pannable': limits.x > 0 || limits.y > 0 ? '' : undefined }).onMount(Frame({ wheel, bounds, state: model }));
                            return keys ? own.on('keydown', HtmlKeyboard.shortcuts(shortcuts), { preventDefault: true }) : own;
                        }),
                        surface: p.part('div', (b) => b.attrs({ 'data-viewport-surface': '', style: `transform:${transform(model)}` }).onMount(Surface())),
                        toolbar: p.part(tb.root, (b) => b.attrs({ 'aria-label': messages.zoom, 'data-viewport-toolbar': '' })),
                        zoomIn: control('zoom-in', zoom(step)),
                        zoomOut: control('zoom-out', zoom(1 / step)),
                        reset: control('reset', Action.Reset()),
                    };
                },
            });
        },
    }),
    { Options, Action, Events, gestures },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Viewport };
