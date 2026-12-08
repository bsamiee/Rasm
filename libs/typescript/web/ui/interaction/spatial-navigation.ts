import { Array, Effect, Option, Order, Result, Schema, Struct } from 'effect';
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

const item = 'data-spatial-navigation-item';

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

const row = (origin: Edges) => (rect: Edges) => overlap(rect, origin, 'y') > 0;

const moves = {
    left: { key: 'ArrowLeft', ctrl: false, run: toward('x', -1) },
    right: { key: 'ArrowRight', ctrl: false, run: toward('x', 1) },
    up: { key: 'ArrowUp', ctrl: false, run: toward('y', -1) },
    down: { key: 'ArrowDown', ctrl: false, run: toward('y', 1) },
    rowStart: { key: 'Home', ctrl: false, run: (rects: readonly Edges[], origin: Edges) => Array.findFirstIndex(rects, row(origin)) },
    rowEnd: { key: 'End', ctrl: false, run: (rects: readonly Edges[], origin: Edges) => Array.findLastIndex(rects, row(origin)) },
    gridStart: { key: 'Home', ctrl: true, run: () => Option.some(0) },
    gridEnd: { key: 'End', ctrl: true, run: (rects: readonly Edges[]) => Option.some(rects.length - 1) },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Move = Schema.Literals(Struct.keys(moves));

const Pressed = { move: Move, at: Schema.Int };

const Message = UiSchema.TaggedEnum({ Pressed, Focused: { index: Schema.Int } });

const Events = UiSchema.TaggedEnum({ Moved: { index: Schema.Int } });

// --- [SERVICES] ------------------------------------------------------------------------

const Grid = Html.ref('SpatialNavigationGrid', 'div');

const Item = Html.ref('SpatialNavigationItem', 'div');

// --- [OPERATIONS] ----------------------------------------------------------------------

const move = (rects: readonly Edges[], at: number, key: Move): Option.Option<number> =>
    Array.get(rects, at).pipe(
        Option.flatMap((origin) => moves[key].run(rects, origin)),
        Option.filter((index) => index !== at),
    );

const Step = Command.make('SpatialNavigationStep', { args: Pressed }, ({ move: key, at }) =>
    Effect.gen(function* () {
        const [grid, origin] = yield* Renderer.Refs.use((refs) => Effect.all([refs.lookup(Grid), refs.lookup(Item.at(at))]));
        const target = yield* Html.Host.useSync((host) =>
            Option.all({ grid, origin }).pipe(
                Option.flatMap(({ grid: node, origin: from }) => {
                    const items = Array.filter(Array.fromIterable(node.querySelectorAll<HTMLElement>(`[${item}]`)), (element) => element.checkVisibility());
                    return Array.findFirstIndex(items, (element) => element === from).pipe(
                        Option.flatMap((position) =>
                            move(
                                Array.map(items, (element) => host.measure(element)),
                                position,
                                key,
                            ),
                        ),
                        Option.flatMap((index) => Array.get(items, index)),
                    );
                }),
            ),
        );
        yield* Html.Host.useSync((host) =>
            Option.match(target, {
                onNone: () => undefined,
                onSome: (element) => {
                    host.focus(element, { preventScroll: true });
                    host.scrollIntoView(element, { block: 'nearest', inline: 'nearest' });
                },
            }),
        );
        return Component.noop;
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SpatialNavigation = Object.assign(
    Html.component({ name: 'SpatialNavigation', props: Schema.Struct({ focused: Schema.Int }), model: Schema.Struct({ focused: Schema.Int }), message: Message, events: Events }).make({
        init: ($) => ({ focused: $.props.focused }),
        onPropsChange: (props, previous) => (props.focused === previous.focused ? undefined : Message.Focused({ index: props.focused })),
        update: {
            Pressed: ($, { move: key, at }) => $.run(Step.make({ move: key, at })),
            Focused: ($, { index }) => (index === $.model.focused ? $.model : $.set({ focused: index }).emit(Events.Moved({ index }))),
        },
        parts: (p, model) => ({
            grid: p.part('div', (b) => b.ref(Grid)),
            item: p.part('div', (b, index: number) =>
                b
                    .ref(Item.at(index))
                    .attrs({ [item]: '', tabindex: index === model.focused ? '0' : '-1' })
                    .on('focus', Message.Focused({ index }))
                    .on('keydown', HtmlKeyboard.shortcuts(Array.map(Struct.keys(moves), (key) => ({ key: moves[key].key, ctrl: moves[key].ctrl, repeat: true, message: Message.Pressed({ move: key, at: index }) }))), { preventDefault: true }),
            ),
        }),
    }),
    { Move, move },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialNavigation };
