import { Array, Effect, Option, Order, Predicate, Result, Schema, Struct } from 'effect';
import { Command, Component, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

type Edges = Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>;

type Move = typeof Move.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const axes = {
    x: { start: 'left', end: 'right', across: 'y', weight: 30 },
    y: { start: 'top', end: 'bottom', across: 'x', weight: 2 },
} as const;

const marks = { grid: 'data-spatial-navigation-grid', item: 'data-spatial-navigation-item', widget: 'data-spatial-navigation-widget' } as const;

const modes = {
    item: { holder: 'item', moves: true, activates: true, crossings: [] },
    cell: { holder: 'item', moves: true, activates: false, crossings: ['enter'] },
    widget: { holder: 'widget', moves: true, activates: false, crossings: [] },
    entered: { holder: 'widget', moves: false, activates: false, crossings: ['exit'] },
    within: { holder: 'widget', moves: false, activates: false, crossings: [] },
} as const;

const MOVE_KEYS = ['left', 'right', 'up', 'down', 'rowStart', 'rowEnd', 'gridStart', 'gridEnd'] as const;

const CROSSING_KEYS = ['enter', 'exit'] as const;

const ACTIVATE_KEYS = ['Enter', ' '] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Move = Schema.Literals(MOVE_KEYS);

const Focus = Schema.Literals(Struct.keys(modes));

const Pressed = { move: Move, at: Schema.Int };

const Crossed = { crossing: Schema.Literals(CROSSING_KEYS), at: Schema.Int };

const Focused = { index: Schema.Int };

const Message = UiSchema.TaggedEnum({ Pressed, Crossed, Focused, Rested: { index: Schema.Int, focus: Focus }, Placed: Focused, Activated: Focused });

const Events = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Activated: { index: Schema.Int } });

// --- [SERVICES] ------------------------------------------------------------------------

const Item = Html.ref('SpatialNavigationItem', 'div');

// --- [OPERATIONS] ----------------------------------------------------------------------

const overlap = (rect: Edges, origin: Edges, axis: keyof typeof axes) => Math.max(0, Math.min(rect[axes[axis].end], origin[axes[axis].end]) - Math.max(rect[axes[axis].start], origin[axes[axis].start]));

const toward =
    (axis: keyof typeof axes, sign: 1 | -1) =>
    (rects: readonly Edges[], origin: Edges): Option.Option<number> => {
        const { start, end, across, weight } = axes[axis];
        const { start: low, end: high } = axes[across];
        const size = origin[high] - origin[low];
        return Array.match(
            Array.filterMap(rects, (rect, index) => {
                const gap = sign > 0 ? rect[start] - origin[end] : origin[start] - rect[end];
                const apart = Math.max(0, rect[low] - origin[high], origin[low] - rect[high]);
                const alignment = size > 0 ? (overlap(rect, origin, across) / size) * 5 : 0;
                return gap >= 0 ? Result.succeed({ index, distance: Math.hypot(gap, apart) + (apart + size / 2) * weight - alignment }) : Result.failVoid;
            }),
            { onEmpty: Option.none, onNonEmpty: (candidates) => Option.some(Array.min(candidates, Order.Struct({ distance: Order.Number, index: Order.Number })).index) },
        );
    };

const rowEdge =
    (edge: 'start' | 'end') =>
    (rects: readonly Edges[], origin: Edges, rtl: boolean): Option.Option<number> =>
        Array.match(
            Array.filterMap(rects, (rect, index) => (overlap(rect, origin, 'y') > 0 ? Result.succeed({ index, rect }) : Result.failVoid)),
            {
                onEmpty: Option.none,
                onNonEmpty: (candidates) => {
                    const pickRight = (edge === 'end') !== rtl;
                    return Option.some(
                        Array.min(
                            candidates,
                            Order.mapInput(Order.Struct({ position: Order.Number, index: Order.Number }), ({ index, rect }) => ({ position: pickRight ? -rect.right : rect.left, index })),
                        ).index,
                    );
                },
            },
        );

const moves = {
    left: { key: 'ArrowLeft', ctrl: false, run: toward('x', -1) },
    right: { key: 'ArrowRight', ctrl: false, run: toward('x', 1) },
    up: { key: 'ArrowUp', ctrl: false, run: toward('y', -1) },
    down: { key: 'ArrowDown', ctrl: false, run: toward('y', 1) },
    rowStart: { key: 'Home', ctrl: false, run: rowEdge('start') },
    rowEnd: { key: 'End', ctrl: false, run: rowEdge('end') },
    gridStart: { key: 'Home', ctrl: true, run: () => Option.some(0) },
    gridEnd: { key: 'End', ctrl: true, run: (rects: readonly Edges[]) => Option.some(rects.length - 1) },
} as const satisfies Record<Move, { readonly key: string; readonly ctrl: boolean; readonly run: (rects: readonly Edges[], origin: Edges, rtl: boolean) => Option.Option<number> }>;

const crossings = {
    enter: { keys: ['Enter', 'F2'], target: (_item: HTMLElement, widgets: readonly HTMLElement[]) => Array.head(widgets) },
    exit: { keys: ['Escape'], target: (item: HTMLElement) => Option.some(item) },
} as const satisfies Record<(typeof CROSSING_KEYS)[number], { readonly keys: readonly string[]; readonly target: (item: HTMLElement, widgets: readonly HTMLElement[]) => Option.Option<HTMLElement> }>;

const marked = (node: Element, mark: string) => Array.filter(Array.fromIterable(node.querySelectorAll<HTMLElement>(`[${mark}]`)), (element) => element.checkVisibility() && !element.matches(':disabled'));

const direct = (widgets: readonly HTMLElement[]) =>
    Option.filter(
        Array.head(widgets),
        (widget) =>
            widgets.length === 1 &&
            !widget.matches(
                ':read-write, textarea, select, input:not([type=button], [type=checkbox], [type=color], [type=file], [type=image], [type=reset], [type=submit]), [role=combobox], [role=grid], [role=listbox], [role=menu], [role=menubar], [role=radiogroup], [role=separator], [role=slider], [role=spinbutton], [role=tablist], [role=textbox], [role=toolbar], [role=tree], [role=treegrid]',
            ),
    );

const move = (rects: readonly Edges[], at: number, request: Move | { readonly key: Move; readonly rtl?: boolean | undefined }): Option.Option<number> => {
    const key = typeof request === 'string' ? request : request.key;
    const rtl = typeof request === 'string' ? false : request.rtl === true;
    return Array.get(rects, at).pipe(
        Option.flatMap((origin) => moves[key].run(rects, origin, rtl)),
        Option.filter((index) => index !== at),
    );
};

const lookup = (at: number) => Renderer.Refs.use((refs) => refs.lookup(Item.at(at))).pipe(Effect.map(Option.filter((node): node is HTMLDivElement => Predicate.hasProperty(node, 'querySelectorAll'))));

const reach = (element: HTMLElement) =>
    Html.Host.useSync((host) => {
        host.focus(element, { preventScroll: true });
        host.scrollIntoView(element, { block: 'nearest', inline: 'nearest' });
    });

const Step = Command.make('SpatialNavigationStep', { args: Pressed }, ({ move: key, at }) =>
    Effect.gen(function* () {
        const origin = yield* lookup(at);
        const target = yield* Html.Host.useSync((host) =>
            origin.pipe(
                Option.flatMap((from) =>
                    Option.flatMap(Option.fromNullishOr(from.closest(`[${marks.grid}]`)), (grid) => {
                        const items = marked(grid, marks.item);
                        const rtl = grid.matches(':dir(rtl)');
                        return Array.findFirstIndex(items, (element) => element === from).pipe(
                            Option.flatMap((position) =>
                                move(
                                    Array.map(items, (element) => host.measure(element)),
                                    position,
                                    { key, rtl },
                                ),
                            ),
                            Option.flatMap((index) => Array.get(items, index)),
                        );
                    }),
                ),
            ),
        );
        yield* Effect.transposeOption(target.pipe(Option.map((element) => reach(direct(marked(element, marks.widget)).pipe(Option.getOrElse(() => element))))));
        return Component.noop;
    }),
);

const Cross = Command.make('SpatialNavigationCross', { args: Crossed }, ({ crossing, at }) =>
    lookup(at).pipe(
        Effect.flatMap((item) =>
            Effect.transposeOption(
                item.pipe(
                    Option.flatMap((node) => crossings[crossing].target(node, marked(node, marks.widget))),
                    Option.map(reach),
                ),
            ),
        ),
        Effect.as(Component.noop),
    ),
);

const Inspect = Command.make('SpatialNavigationInspect', { args: Focused }, ({ index }) =>
    Effect.gen(function* () {
        const item = Option.getOrUndefined(yield* lookup(index));
        if (item === undefined) {
            return Component.noop;
        }
        const widgets = marked(item, marks.widget);
        const lone = Option.getOrUndefined(direct(widgets));
        if (item.matches(':focus') && lone !== undefined) {
            yield* reach(lone);
            return Component.noop;
        }
        if (Array.some(widgets, (element) => element.matches(':has(:focus)'))) {
            return Message.Rested({ index, focus: 'within' });
        }
        if (lone !== undefined) {
            return Message.Rested({ index, focus: 'widget' });
        }
        if (Array.some(widgets, (element) => element.matches(':focus'))) {
            return Message.Rested({ index, focus: 'entered' });
        }
        return Message.Rested({ index, focus: widgets.length === 0 ? 'item' : 'cell' });
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SpatialNavigation = Object.assign(
    Html.component({ name: 'SpatialNavigation', props: Schema.Struct({ focused: Schema.Int }), model: Schema.Struct({ focused: Schema.Int, focus: Focus }), message: Message, events: Events }).make({
        init: ($) => $.set({ focused: $.props.focused, focus: 'item' }).run(Inspect.make({ index: $.props.focused })),
        onPropsChange: (props, previous) => (props.focused === previous.focused ? undefined : Message.Placed({ index: props.focused })),
        update: {
            Pressed: ($, args) => $.run(Step.make(args)),
            Crossed: ($, args) => $.run(Cross.make(args)),
            Focused: ($, args) => $.run(Inspect.make(args)),
            Rested: ($, { index, focus }) => $.set({ focused: index, focus }).emit(...(index === $.model.focused ? [] : [Events.Moved({ index })])),
            Placed: ($, { index }) => $.evolve({ focused: index }).run(Inspect.make({ index })),
            Activated: ($, { index }) => $.emit(Events.Activated({ index })),
        },
        parts: (p, model) => {
            const holds = (index: number, holder: (typeof modes)[keyof typeof modes]['holder']) => (index === model.focused && modes[model.focus].holder === holder ? '0' : '-1');
            return {
                grid: p.part((b) => b.attr(marks.grid, '')),
                item: p.part('div', (b, index: number) => {
                    const { moves: moving, activates, crossings: crossed } = modes[index === model.focused ? model.focus : 'item'];
                    return b
                        .ref(Item.at(index))
                        .attrs({ [marks.item]: '', tabindex: holds(index, 'item') })
                        .on('focus', Message.Focused({ index }))
                        .on(
                            'keydown',
                            HtmlKeyboard.shortcuts([
                                ...(moving ? Array.map(MOVE_KEYS, (key) => ({ key: moves[key].key, ctrl: moves[key].ctrl, repeat: true, message: Message.Pressed({ move: key, at: index }) })) : []),
                                ...(activates ? Array.map(ACTIVATE_KEYS, (key) => ({ key, shift: false, message: Message.Activated({ index }) })) : []),
                                ...Array.flatMap(crossed, (crossing: keyof typeof crossings) => Array.map(crossings[crossing].keys, (key) => ({ key, whileTyping: true, message: Message.Crossed({ crossing, at: index }) }))),
                            ]),
                            { preventDefault: true },
                        );
                }),
                widget: p.part((b, index: number) => b.attrs({ [marks.widget]: '', tabindex: holds(index, 'widget') }).on('focusin', Message.Focused({ index }))),
            };
        },
    }),
    { Move, move },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialNavigation };
