import { translate } from '@rasm/format/translate';
import { PanZoom } from '@rasm/web-motion/gestures/pan-zoom';
import { Effect, MutableRef, Number, Option, Record, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema, View } from 'effect/ui';
import { Html, HtmlKeyboard, HtmlMount } from 'effect/ui/html';
import { Toolbar, ToolbarProps } from 'effect/ui/kit';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const TOOLBAR_ITEMS = [{ value: 'zoom-out' }, { value: 'reset' }, { value: 'zoom-in' }] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Size = Schema.Struct({ width: Schema.Finite, height: Schema.Finite });

const State = Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite, frame: Size, content: Size });

const Options = Schema.Struct({
    step: Schema.Finite.check(Schema.isGreaterThan(1)),
    wheel: PanZoom.Options.fields.wheel,
    bounds: Schema.Struct({ minimum: Schema.Finite.check(Schema.isGreaterThan(0)), maximum: Schema.Finite }),
    keys: Schema.Boolean,
    toolbar: Schema.optionalKey(Schema.Struct({ orientation: ToolbarProps.fields.orientation, loopFocus: ToolbarProps.fields.loopFocus })),
});

const Action = UiSchema.TaggedEnum({ Moved: { change: PanZoom.Change }, Reset: {}, Measured: { box: Schema.Literals(['frame', 'content']), size: Size } });

const Events = UiSchema.TaggedEnum({ Changed: { scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate('en', { zoom: 'Zoom', zoomIn: 'Zoom in', zoomOut: 'Zoom out', zoomReset: 'Reset zoom' }, { ar: { zoom: 'التكبير', zoomIn: 'تكبير', zoomOut: 'تصغير', zoomReset: 'إعادة ضبط التكبير' }, fa: { zoom: 'بزرگ‌نمایی', zoomIn: 'بزرگ‌نمایی بیشتر', zoomOut: 'کوچک‌نمایی', zoomReset: 'بازنشانی بزرگ‌نمایی' } });

// --- [TRANSFORMS]

const room = ({ scale, content, frame }: typeof State.Type) => ({ x: Number.max(0, scale * content.width - frame.width) / 2, y: Number.max(0, scale * content.height - frame.height) / 2 });

const clamp = (s: typeof State.Type, l = room(s)) => State.make({ ...s, x: Number.clamp(s.x, { minimum: -l.x, maximum: l.x }), y: Number.clamp(s.y, { minimum: -l.y, maximum: l.y }) });

const apply = (m: typeof State.Type, action: typeof Action.Type, bounds: (typeof Options.Type)['bounds']): typeof State.Type =>
    Action.match(action, {
        Moved: ({ change: { origin, factor, delta } }) => {
            const scale = Number.clamp(m.scale * factor, bounds);
            const ratio = scale / m.scale;
            const x = origin.x - m.frame.width / 2;
            const y = origin.y - m.frame.height / 2;
            return clamp(State.make({ ...m, scale, x: x + delta.x - ratio * (x - m.x), y: y + delta.y - ratio * (y - m.y) }));
        },
        Reset: () => clamp(State.make({ ...m, scale: Number.clamp(1, bounds), x: 0, y: 0 })),
        Measured: ({ box, size }) => clamp(State.make({ ...m, [box]: size })),
    });

const transform = ({ x, y, scale }: Pick<typeof State.Type, 'x' | 'y' | 'scale'>) => `translate3d(${x}px, ${y}px, 0) scale(${scale})`;

// --- [GESTURES]

const Frame = Mount.makeStream('ViewportFrame', { args: { gesture: PanZoom.Options, bounds: Options.fields.bounds, state: State } }, (node: HTMLElement, initial, changes) => {
    const latest = MutableRef.make(initial);
    const surface = node.querySelector<HTMLElement>('[data-viewport-surface]');
    const show = (change: Option.Option<typeof PanZoom.Change.Type>) =>
        Effect.sync(() => {
            const { state, bounds } = MutableRef.get(latest);
            surface?.style.setProperty('transform', change.pipe(Option.match({ onNone: () => state, onSome: (pending) => apply(state, Action.Moved({ change: pending }), bounds) }), transform));
        });
    return Stream.merge(
        HtmlMount.size(node).pipe(Stream.map((size) => Action.Measured({ box: 'frame', size }))),
        changes.pipe(
            Stream.tap((next) => Effect.sync(() => MutableRef.set(latest, next))),
            Stream.map(Struct.get('gesture')),
            Stream.changesWith(Schema.toEquivalence(PanZoom.Options)),
            (gestures) => PanZoom.stream(node, initial.gesture, gestures),
            Stream.flatMap(PanZoom.Event.match({ Previewed: ({ change }) => Option.some(change).pipe(show, Stream.fromEffectDrain), Committed: ({ change }) => Stream.succeed(Action.Moved({ change })), Cancelled: () => Option.none().pipe(show, Stream.fromEffectDrain) })),
        ),
    );
});

const Surface = Mount.makeStream('ViewportSurface', {}, (node: HTMLElement) => HtmlMount.size(node).pipe(Stream.map((size) => Action.Measured({ box: 'content', size }))));

// --- [COMPONENT]

const Viewport = Object.assign(
    Html.component({ name: 'Viewport', props: Options, model: State, message: Action, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
        init: ($) => State.make({ scale: Number.clamp(1, $.props.bounds), x: 0, y: 0, frame: { width: 0, height: 0 }, content: { width: 0, height: 0 } }),
        update: ($, action) => {
            const next = apply($.model, action, $.props.bounds);
            return next.scale === $.model.scale && next.x === $.model.x && next.y === $.model.y ? next : $.set(next).emit(Events.Changed({ scale: next.scale, x: next.x, y: next.y }));
        },
        parts: (p, model) => {
            const { step, bounds, keys, toolbar } = p.props;
            const { width, height } = model.frame;
            const messages = texts(p.reads.locale);
            const limits = room(model);
            const pannable = limits.x > 0 || limits.y > 0;
            const moved = (factor: number, x = 0, y = 0) => Action.Moved({ change: PanZoom.Change.make({ factor, delta: { x, y }, origin: { x: width / 2, y: height / 2 } }) });
            const pan = (ok: boolean, [a, b]: readonly [string, string], [x, y]: readonly [number, number]) => (ok ? [a, b].map((key, i) => ({ key, repeat: true, message: moved(1, x * (1 - 2 * i) * (1 - 1 / step), y * (1 - 2 * i) * (1 - 1 / step)) })) : []);
            const shortcuts = [...Record.collect({ '+': step, '=': step, '-': 1 / step }, (key, f) => ({ key, repeat: true, message: moved(f) })), { key: '0', message: Action.Reset() }, ...pan(limits.x > 0, ['ArrowLeft', 'ArrowRight'], [width, 0]), ...pan(limits.y > 0, ['ArrowUp', 'ArrowDown'], [0, height])];
            return p.child(Toolbar, {
                props: { items: TOOLBAR_ITEMS, orientation: toolbar?.orientation, loopFocus: toolbar?.loopFocus },
                parts: (tb) => {
                    const control = (value: (typeof TOOLBAR_ITEMS)[number]['value'], message: typeof Action.Type) => {
                        const own = p.part('button', (b) => b.attr('aria-controls', p.id('frame')).on('click', message));
                        return View.wrapPart(own, <B extends View.PartTarget<'button'> & { readonly key: (key: string) => View.PartTarget<'button'> }>(element: B) => own(tb.button({ element, value })));
                    };
                    return {
                        scale: model.scale,
                        labels: { zoom: messages.zoom, zoomIn: messages.zoomIn, zoomOut: messages.zoomOut, reset: messages.zoomReset },
                        frame: p.part('div', (b) => {
                            const own = b.attrs({ id: p.id('frame'), tabindex: keys ? '0' : undefined, 'data-viewport': '', 'data-pannable': pannable ? '' : undefined }).onMount(Frame({ gesture: { pan: pannable, ...Struct.pick(p.props, ['wheel']) }, bounds, state: model }));
                            return keys ? own.on('keydown', HtmlKeyboard.shortcuts(shortcuts), { preventDefault: true }) : own;
                        }),
                        surface: p.part('div', (b) => b.attrs({ 'data-viewport-surface': '', style: `transform:${transform(model)}` }).onMount(Surface())),
                        toolbar: p.part(tb.root, (b) => b.attrs({ 'aria-label': messages.zoom, 'data-viewport-toolbar': '' })),
                        zoomIn: control('zoom-in', moved(step)),
                        zoomOut: control('zoom-out', moved(1 / step)),
                        reset: control('reset', Action.Reset()),
                    };
                },
            });
        },
    }),
    { Options, Action, Events },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Viewport };
