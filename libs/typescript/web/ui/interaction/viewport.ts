import { Effect, Number, Queue, Record, Ref, Schema, Stream } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { addPinchListeners, motionValue, PanSession } from 'motion-dom';
import { Resize } from '#/interaction/resize';
import { Messages } from '#/messages';

// --- [MODELS] --------------------------------------------------------------------------

class Point extends Schema.Opaque<Point>()(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })) {}
class State extends Schema.Opaque<State>()(Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite, frame: Resize.Size, content: Resize.Size })) {}
class Options extends Schema.Opaque<Options>()(Schema.Struct({ step: Schema.Finite.check(Schema.isGreaterThan(1)), wheel: Schema.Finite.check(Schema.isGreaterThan(0)), bounds: Schema.Struct({ minimum: Schema.Finite.check(Schema.isGreaterThan(0)), maximum: Schema.Finite }), keys: Schema.Boolean })) {}
const Action = UiSchema.TaggedEnum({ Pan: { delta: Point }, Scale: { factor: Schema.Finite, origin: Point }, Reset: {}, Measured: { box: Schema.Literals(['frame', 'content']), size: Resize.Size } });
const Events = UiSchema.TaggedEnum({ Changed: { scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const room = ({ scale, content, frame }: State) => ({ x: Math.max(0, scale * content.width - frame.width) / 2, y: Math.max(0, scale * content.height - frame.height) / 2 });
const clamp = (s: State, l = room(s)) => State.make({ ...s, x: Number.clamp(s.x, { minimum: -l.x, maximum: l.x }), y: Number.clamp(s.y, { minimum: -l.y, maximum: l.y }) });
const apply = (m: State, action: typeof Action.Type, bounds: Options['bounds']): State =>
    Action.match(action, {
        Pan: ({ delta }) => clamp(State.make({ ...m, x: m.x + delta.x, y: m.y + delta.y })),
        Scale: ({ factor, origin }) => {
            const scale = Number.clamp(m.scale * factor, bounds);
            return clamp(State.make({ ...m, scale, x: origin.x - m.frame.width / 2 - (scale / m.scale) * (origin.x - m.frame.width / 2 - m.x), y: origin.y - m.frame.height / 2 - (scale / m.scale) * (origin.y - m.frame.height / 2 - m.y) }));
        },
        Reset: () => clamp(State.make({ ...m, scale: Number.clamp(1, bounds), x: 0, y: 0 })),
        Measured: ({ box, size }) => clamp(State.make({ ...m, [box]: size })),
    });
const transform = ({ x, y, scale }: Pick<State, 'x' | 'y' | 'scale'>) => `translate3d(${x}px, ${y}px, 0) scale(${scale})`;
const scaleAt = (node: HTMLElement, factor: number, x: number, y: number, r = node.getBoundingClientRect()) => Action.Scale({ factor, origin: Point.make({ x: x - r.left, y: y - r.top }) });
const when = (ok: boolean, run: () => void): void => (ok ? run() : undefined);

const gestures = (node: HTMLElement, { wheel, live }: Pick<Options, 'wheel'> & { readonly live?: (() => { readonly state: State; readonly bounds: Options['bounds']; readonly surface: HTMLElement | null }) | undefined }) =>
    Stream.callback<typeof Action.Type>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const active = new Set<PanSession>();
                const emit = (a: typeof Action.Type): void => {
                    Queue.offerUnsafe(queue, a);
                };
                const preview = (a: typeof Action.Type, c = live?.()) => c?.surface?.style.setProperty('transform', transform(apply(c.state, a, c.bounds)));
                const onPan = (p: { readonly x: number; readonly y: number }) => when(p.x !== 0 || p.y !== 0, () => emit(Action.Pan({ delta: Point.make(p) })));
                const scaleEv = (scale: number, p: { readonly x: number; readonly y: number }) => scaleAt(node, scale, p.x, p.y);
                const pinch = addPinchListeners(
                    node,
                    () => [motionValue(1), motionValue(0), motionValue(0), motionValue(0)],
                    () => ({ rotate: false, pan: false, elastic: 0 }),
                    () => ({ onPinch: (_e, { scale, point }) => when(scale > 0 && live !== undefined, () => preview(scaleEv(scale, point))), onComplete: (_e, { scale, point }) => when(scale > 0 && scale !== 1, () => emit(scaleEv(scale, point))) }),
                );
                const onWheel = (e: WheelEvent) =>
                    when(e.ctrlKey && e.deltaY !== 0, () => {
                        e.preventDefault();
                        emit(scaleAt(node, Math.exp(-e.deltaY * wheel), e.clientX, e.clientY));
                    });
                const onDown = (e: PointerEvent) =>
                    when(e.isPrimary && e.button === 0, () => {
                        active.forEach((s) => s.end());
                        active.clear();
                        const pan = new PanSession(e, { onMove: (_e, { delta, offset }) => (live === undefined ? onPan(delta) : preview(Action.Pan({ delta: Point.make(offset) }))), onEnd: (_e, { offset }) => when(active.delete(pan) && live !== undefined, () => onPan(offset)) }, { element: node, distanceThreshold: 1 });
                        active.add(pan);
                    });
                node.addEventListener('wheel', onWheel, { passive: false });
                node.addEventListener('pointerdown', onDown);
                return () => {
                    pinch();
                    active.forEach((s) => s.end());
                    node.removeEventListener('wheel', onWheel);
                    node.removeEventListener('pointerdown', onDown);
                };
            }),
            Effect.sync,
        ),
    );

const Frame = Mount.makeStream('ViewportFrame', { args: { wheel: Options.fields.wheel, bounds: Options.fields.bounds, state: State } }, (node: HTMLElement, initial, changes) => {
    const latest = Ref.makeUnsafe(initial);
    return Stream.merge(
        changes.pipe(Stream.mapEffect((n) => Ref.set(latest, n).pipe(Effect.as(Component.noop)))),
        Stream.merge(gestures(node, { wheel: initial.wheel, live: () => ({ ...Ref.getUnsafe(latest), surface: node.querySelector<HTMLElement>('[data-viewport-surface]') }) }), Resize.observe(node).pipe(Stream.map((size) => Action.Measured({ box: 'frame', size })))),
    );
});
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
            const { step, wheel, bounds, keys } = p.props;
            const { width, height } = model.frame;
            const messages = Messages.builtin(p.reads.locale);
            const limits = room(model);
            const zoom = (factor: number) => Action.Scale({ factor, origin: Point.make({ x: width / 2, y: height / 2 }) });
            const pan = (ok: boolean, [a, b]: readonly [string, string], [x, y]: readonly [number, number]) => (ok ? [a, b].map((key, i) => ({ key, repeat: true, message: Action.Pan({ delta: Point.make({ x: x * (1 - 2 * i) * (1 - 1 / step), y: y * (1 - 2 * i) * (1 - 1 / step) }) }) })) : []);
            const shortcuts = [...Record.collect({ '+': step, '=': step, '-': 1 / step }, (key, f) => ({ key, repeat: true, message: zoom(f) })), { key: '0', message: Action.Reset() }, ...pan(limits.x > 0, ['ArrowLeft', 'ArrowRight'], [width, 0]), ...pan(limits.y > 0, ['ArrowUp', 'ArrowDown'], [0, height])];
            const control = (message: typeof Action.Type) => p.part('button', (b) => b.attrs({ type: 'button', 'aria-controls': p.id('frame') }).on('click', message));
            return {
                scale: model.scale,
                labels: { zoom: messages.zoom, zoomIn: messages.zoomIn, zoomOut: messages.zoomOut, reset: messages.zoomReset },
                frame: p.part('div', (b) => {
                    const own = b.attrs({ id: p.id('frame'), tabindex: keys ? '0' : undefined, 'data-viewport': '', 'data-pannable': limits.x > 0 || limits.y > 0 ? '' : undefined }).onMount(Frame({ wheel, bounds, state: model }));
                    return keys ? own.on('keydown', HtmlKeyboard.shortcuts(shortcuts), { preventDefault: true }) : own;
                }),
                surface: p.part('div', (b) => b.attrs({ 'data-viewport-surface': '', style: `transform:${transform(model)}` }).onMount(Surface())),
                toolbar: p.part((b) => b.attrs({ role: 'group', 'aria-label': messages.zoom, 'data-viewport-toolbar': '' })),
                zoomIn: control(zoom(step)),
                zoomOut: control(zoom(1 / step)),
                reset: control(Action.Reset()),
            };
        },
    }),
    { Options, Action, Events, gestures },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Viewport };
