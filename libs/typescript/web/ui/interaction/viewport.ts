import { Gesture } from '@use-gesture/vanilla';
import { Effect, Number, Queue, Record, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { Messages } from '#/messages';

// --- [TYPES] ---------------------------------------------------------------------------

type Action = typeof Action.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const axes = { x: 'width', y: 'height' } as const;

const arrows = {
    ArrowLeft: { axis: 'x', sign: 1 },
    ArrowRight: { axis: 'x', sign: -1 },
    ArrowUp: { axis: 'y', sign: 1 },
    ArrowDown: { axis: 'y', sign: -1 },
} as const satisfies Record.ReadonlyRecord<string, { readonly axis: keyof typeof axes; readonly sign: 1 | -1 }>;

// --- [MODELS] --------------------------------------------------------------------------

class Size extends Schema.Opaque<Size>()(Schema.Struct({ width: Schema.Finite, height: Schema.Finite })) {}
class Point extends Schema.Opaque<Point>()(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })) {}
class State extends Schema.Opaque<State>()(Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite, frame: Size, content: Size })) {}

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        step: Schema.Finite.check(Schema.isGreaterThan(1)),
        wheel: Schema.Finite.check(Schema.isGreaterThan(0)),
        bounds: Schema.Struct({ minimum: Schema.Finite.check(Schema.isGreaterThan(0)), maximum: Schema.Finite }),
        keys: Schema.Boolean,
    }),
) {}

const Action = UiSchema.TaggedEnum({
    Pan: { delta: Point },
    Scale: { factor: Schema.Finite, origin: Point },
    Reset: {},
    Measured: { box: Schema.Literals(['frame', 'content']), size: Size },
});

const Events = UiSchema.TaggedEnum({
    Changed: { scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const room = (state: State) => Record.map(axes, (dimension) => Math.max(0, state.scale * state.content[dimension] - state.frame[dimension]) / 2);

const clampPosition = (state: State) => {
    const limits = room(state);
    return State.make({ ...state, ...Record.map(axes, (_, axis) => Number.clamp(state[axis], { minimum: -limits[axis], maximum: limits[axis] })) });
};

const sizes = (node: HTMLElement) =>
    Stream.callback<Size>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const observer = new ResizeObserver(() => {
                    Queue.offerUnsafe(queue, Size.make({ width: node.offsetWidth, height: node.offsetHeight }));
                });
                observer.observe(node);
                return observer;
            }),
            (observer) => Effect.sync(() => observer.disconnect()),
        ),
    );

const gestures = (node: HTMLElement, { wheel }: Pick<Options, 'wheel'>) =>
    Stream.callback<Action>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const local = (x: number, y: number) => {
                    const { left, top } = node.getBoundingClientRect();
                    return Point.make({ x: x - left, y: y - top });
                };
                return new Gesture(
                    node,
                    {
                        onDrag: ({ delta: [x, y], pinching }) => (pinching !== true && (x !== 0 || y !== 0) ? Queue.offerUnsafe(queue, Action.Pan({ delta: Point.make({ x, y }) })) : undefined),
                        onPinch: ({ first, offset: [scale], memo, origin: [x, y] }) => {
                            const previous = Number.isNumber(memo) ? memo : scale;
                            if (!first && previous > 0 && scale > 0) {
                                Queue.offerUnsafe(queue, Action.Scale({ factor: scale / previous, origin: local(x, y) }));
                            }
                            return scale;
                        },
                        onWheel: ({ event, ctrlKey, delta: [, dy] }) => {
                            if (ctrlKey && dy !== 0) {
                                event.preventDefault();
                                Queue.offerUnsafe(queue, Action.Scale({ factor: Math.exp(-dy * wheel), origin: local(event.clientX, event.clientY) }));
                            }
                        },
                    },
                    { drag: { pointer: { touch: true } }, pinch: { pointer: { touch: true }, pinchOnWheel: false, preventDefault: true }, eventOptions: { passive: false } },
                );
            }),
            (gesture) => Effect.sync(() => gesture.destroy()),
        ),
    );

const Frame = Mount.makeStream('ViewportFrame', { args: { wheel: Options.fields.wheel } }, (node: HTMLElement, _, changes) => Stream.merge(changes.pipe(Stream.switchMap((args) => gestures(node, args))), sizes(node).pipe(Stream.map((size) => Action.Measured({ box: 'frame', size })))));

const Surface = Mount.makeStream('ViewportSurface', {}, (node: HTMLElement) => sizes(node).pipe(Stream.map((size) => Action.Measured({ box: 'content', size }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Viewport = Object.assign(
    Html.component({
        name: 'Viewport',
        props: Options,
        model: State,
        message: Action,
        events: Events,
        reads: { locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: ($) => State.make({ scale: Number.clamp(1, $.props.bounds), x: 0, y: 0, frame: Size.make({ width: 0, height: 0 }), content: Size.make({ width: 0, height: 0 }) }),
        update: ($, action) => {
            const {
                model,
                props: { bounds },
            } = $;
            const next = Action.match(action, {
                Pan: ({ delta }) => clampPosition(State.make({ ...model, ...Record.map(axes, (_, axis) => model[axis] + delta[axis]) })),
                Scale: ({ factor, origin }) => {
                    const scale = Number.clamp(model.scale * factor, bounds);
                    return clampPosition(
                        State.make({
                            ...model,
                            scale,
                            ...Record.map(axes, (dimension, axis) => {
                                const focal = origin[axis] - model.frame[dimension] / 2;
                                return focal - (scale / model.scale) * (focal - model[axis]);
                            }),
                        }),
                    );
                },
                Reset: () => clampPosition(State.make({ ...model, scale: Number.clamp(1, bounds), x: 0, y: 0 })),
                Measured: ({ box, size }) => clampPosition(State.make({ ...model, [box]: size })),
            });
            return next.scale === model.scale && next.x === model.x && next.y === model.y ? next : $.set(next).emit(Events.Changed({ scale: next.scale, x: next.x, y: next.y }));
        },
        parts: (p, model) => {
            const { step, wheel, keys } = p.props;
            const messages = Messages.builtin(p.reads.locale);
            const limits = room(model);
            const origin = Point.make(Record.map(axes, (dimension) => model.frame[dimension] / 2));
            const zoom = (factor: number) => Action.Scale({ factor, origin });
            const shortcuts = [
                ...Record.collect({ '+': step, '=': step, '-': 1 / step }, (key, factor) => ({ key, repeat: true, message: zoom(factor) })),
                { key: '0', message: Action.Reset() },
                ...Record.collect(
                    Record.filter(arrows, ({ axis }) => limits[axis] > 0),
                    (key, { axis, sign }) => ({ key, repeat: true, message: Action.Pan({ delta: Point.make(Record.map(axes, (dimension, other) => (other === axis ? sign * model.frame[dimension] * (1 - 1 / step) : 0))) }) }),
                ),
            ];
            const frame = p.part('div', (b) => {
                const own = b.attrs({ id: p.id('frame'), tabindex: keys ? '0' : undefined, 'data-viewport': '', 'data-pannable': Record.some(limits, (limit) => limit > 0) ? '' : undefined }).onMount(Frame({ wheel }));
                return keys ? own.on('keydown', HtmlKeyboard.shortcuts(shortcuts), { preventDefault: true }) : own;
            });
            const control = (message: Action) => p.part('button', (b) => b.attrs({ type: 'button', 'aria-controls': p.id('frame') }).on('click', message));
            return {
                scale: model.scale,
                labels: { zoom: messages.zoom, zoomIn: messages.zoomIn, zoomOut: messages.zoomOut, reset: messages.zoomReset },
                frame,
                surface: p.part('div', (b) =>
                    b
                        .attr('data-viewport-surface', '')
                        .style({ transform: `translate3d(${model.x}px, ${model.y}px, 0) scale(${model.scale})` })
                        .onMount(Surface()),
                ),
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
