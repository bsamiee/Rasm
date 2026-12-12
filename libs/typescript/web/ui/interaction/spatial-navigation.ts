import { Array, Effect, Number, Option, Order, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Command, Component, Renderer, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SCORING = { crossWeightX: 30, crossWeightY: 2, alignmentWeight: 5 } as const;

const INTERACTIVE_WIDGET_SELECTOR = [
    ':read-write',
    'textarea',
    'select',
    'input:not([type=button], [type=checkbox], [type=color], [type=file], [type=image], [type=reset], [type=submit])',
    ...['combobox', 'grid', 'listbox', 'menu', 'menubar', 'radiogroup', 'separator', 'slider', 'spinbutton', 'tablist', 'textbox', 'toolbar', 'tree', 'treegrid'].map((role) => `[role=${role}]`),
].join(', ');

const MOVE_KEYS = {
    left: { key: 'ArrowLeft', ctrl: false },
    right: { key: 'ArrowRight', ctrl: false },
    up: { key: 'ArrowUp', ctrl: false },
    down: { key: 'ArrowDown', ctrl: false },
    rowStart: { key: 'Home', ctrl: false },
    rowEnd: { key: 'End', ctrl: false },
    gridStart: { key: 'Home', ctrl: true },
    gridEnd: { key: 'End', ctrl: true },
} as const;

const MODES = {
    item: { holder: 'item', moves: true, activates: true },
    cell: { holder: 'item', moves: true, cross: 'enter' },
    widget: { holder: 'widget', moves: true },
    entered: { holder: 'widget', cross: 'exit' },
    within: { holder: 'widget' },
} as const;

const CROSSING_KEYS = {
    enter: ['Enter', 'F2'],
    exit: ['Escape'],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Move = Schema.Literals(Struct.keys(MOVE_KEYS));

const Focus = Schema.Literals(Struct.keys(MODES));

const Crossing = Schema.Literals(Struct.keys(CROSSING_KEYS));

const Message = UiSchema.TaggedEnum({
    Pressed: { move: Move },
    Crossed: { crossing: Crossing },
    Focused: { index: Schema.Int },
    Rested: { index: Schema.Int, focus: Focus },
    Placed: { index: Schema.Int },
    Activated: {},
});

const Events = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Activated: { index: Schema.Int } });

const Item = Html.ref('SpatialNavigationItem', 'div');

// --- [OPERATIONS] ----------------------------------------------------------------------

const pickMin = (items: readonly { readonly index: number; readonly score: number }[]): Option.Option<number> => Array.match(items, { onEmpty: Option.none, onNonEmpty: (list) => Option.some(Array.min(list, Order.Struct({ score: Number.Order, index: Number.Order })).index) });

const toward = (
    rects: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[],
    origin: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>,
    { axis, sign, scoring }: { readonly axis: 'x' | 'y'; readonly sign: 1 | -1; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> },
): Option.Option<number> => {
    const [start, end, low, high, weight] = axis === 'x' ? (['left', 'right', 'top', 'bottom', scoring.crossWeightX ?? DEFAULT_SCORING.crossWeightX] as const) : (['top', 'bottom', 'left', 'right', scoring.crossWeightY ?? DEFAULT_SCORING.crossWeightY] as const);
    const size = origin[high] - origin[low];
    return pickMin(
        Array.filterMap(rects, (r, index) => {
            const gap = sign > 0 ? r[start] - origin[end] : origin[start] - r[end];
            const apart = Number.max(0, Number.max(r[low] - origin[high], origin[low] - r[high]));
            const align = size > 0 ? (Number.max(0, Number.min(r[high], origin[high]) - Number.max(r[low], origin[low])) / size) * (scoring.alignmentWeight ?? DEFAULT_SCORING.alignmentWeight) : 0;
            return gap >= 0 ? Result.succeed({ index, score: Math.hypot(gap, apart) + (apart + size / 2) * weight - align }) : Result.failVoid;
        }),
    );
};

const rowEdge = (rects: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], origin: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, { edge, rtl }: { readonly edge: 'start' | 'end'; readonly rtl: boolean }): Option.Option<number> =>
    pickMin(Array.filterMap(rects, (r, index) => (Number.min(r.bottom, origin.bottom) - Number.max(r.top, origin.top) > 0 ? Result.succeed({ index, score: (edge === 'end') === rtl ? r.left : -r.right }) : Result.failVoid)));

const moves = {
    left: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], o: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, c: { readonly rtl: boolean; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => toward(r, o, { axis: 'x', sign: -1, scoring: c.scoring }),
    right: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], o: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, c: { readonly rtl: boolean; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => toward(r, o, { axis: 'x', sign: 1, scoring: c.scoring }),
    up: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], o: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, c: { readonly rtl: boolean; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => toward(r, o, { axis: 'y', sign: -1, scoring: c.scoring }),
    down: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], o: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, c: { readonly rtl: boolean; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => toward(r, o, { axis: 'y', sign: 1, scoring: c.scoring }),
    rowStart: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], o: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, c: { readonly rtl: boolean; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => rowEdge(r, o, { edge: 'start', rtl: c.rtl }),
    rowEnd: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], o: Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>, c: { readonly rtl: boolean; readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => rowEdge(r, o, { edge: 'end', rtl: c.rtl }),
    gridStart: () => Option.some(0),
    gridEnd: (r: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[]) => Option.some(r.length - 1),
} as const satisfies Record<typeof Move.Type, (...args: never[]) => Option.Option<number>>;

const crossings = {
    enter: (_item: HTMLElement, widgets: readonly HTMLElement[]) => Array.head(widgets),
    exit: (item: HTMLElement) => Option.some(item),
} as const satisfies Record<typeof Crossing.Type, (item: HTMLElement, widgets: readonly HTMLElement[]) => Option.Option<HTMLElement>>;

const keyHandlers = Record.map(MODES, (m) =>
    HtmlKeyboard.shortcuts([
        ...('moves' in m ? Struct.keys(MOVE_KEYS).map((key) => ({ key: MOVE_KEYS[key].key, ctrl: MOVE_KEYS[key].ctrl, repeat: true, message: Message.Pressed({ move: key }) })) : []),
        ...('activates' in m ? ['Enter', ' '].map((key) => ({ key, shift: false, message: Message.Activated() })) : []),
        ...('cross' in m ? CROSSING_KEYS[m.cross].map((key) => ({ key, whileTyping: true, message: Message.Crossed({ crossing: m.cross }) })) : []),
    ]),
);

const measured = (host: { readonly measure: (el: Element) => Html.Rect }, node: Element, mark: string) =>
    Array.filterMap(Array.fromIterable(node.querySelectorAll<HTMLElement>(`[${mark}]`)), (el) => {
        const rect = el.matches(':disabled') ? undefined : host.measure(el);
        return rect !== undefined && rect.width > 0 && rect.height > 0 ? Result.succeed({ element: el, rect }) : Result.failVoid;
    });

const widgetsOf = (host: { readonly measure: (el: Element) => Html.Rect }, node: Element) => measured(host, node, 'data-spatial-navigation-widget').map(Struct.get('element'));

const direct = ([w, ...r]: readonly HTMLElement[]) => (w !== undefined && r.length === 0 && !w.matches(INTERACTIVE_WIDGET_SELECTOR) ? Option.some(w) : Option.none());

const move = (rects: readonly Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>[], at: number, request: typeof Move.Type | { readonly key: typeof Move.Type; readonly rtl?: boolean | undefined; readonly scoring?: Partial<Record<keyof typeof DEFAULT_SCORING, number>> | undefined }): Option.Option<number> => {
    const { key, rtl = false, scoring = {} } = typeof request === 'string' ? { key: request } : request;
    const origin = rects[at];
    return origin === undefined ? Option.none() : Option.filter(moves[key](rects, origin, { rtl, scoring }), (index) => index !== at);
};

const lookup = (at: number) => Renderer.Refs.use((refs) => refs.lookup(Item.at(at))).pipe(Effect.map(Option.filter((node): node is HTMLDivElement => Predicate.hasProperty(node, 'querySelectorAll'))));

const reach = (el: HTMLElement) =>
    Html.Host.useSync((host) => {
        host.focus(el, { preventScroll: true });
        host.scrollIntoView(el, { block: 'nearest', inline: 'nearest' });
    });

const focusFrom = (at: number, pick: (host: { readonly measure: (el: Element) => Html.Rect }, item: HTMLDivElement) => Option.Option<HTMLElement>) =>
    lookup(at).pipe(
        Effect.flatMap((found) => Html.Host.useSync((host) => Option.flatMap(found, (item) => pick(host, item)))),
        Effect.flatMap((target) => target.pipe(Option.map(reach), Effect.transposeOption, Effect.as(Component.noop))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Step = Command.make('SpatialNavigationStep', { args: { move: Move, at: Schema.Int } }, ({ move: key, at }) =>
    focusFrom(at, (host, from) => {
        const grid = from.closest('[data-spatial-navigation-grid]');
        const entries = grid === null ? [] : measured(host, grid, 'data-spatial-navigation-item');
        const pos = entries.findIndex(({ element }) => element === from);
        const hit = grid === null || pos === -1 ? Option.none() : move(entries.map(Struct.get('rect')), pos, { key, rtl: grid.matches(':dir(rtl)') }).pipe(Option.flatMap((i) => Array.get(entries, i)));
        return Option.map(hit, ({ element }) => Option.getOrElse(direct(widgetsOf(host, element)), () => element));
    }),
);

const Cross = Command.make('SpatialNavigationCross', { args: { crossing: Crossing, at: Schema.Int } }, ({ crossing, at }) => focusFrom(at, (host, node) => crossings[crossing](node, widgetsOf(host, node))));

const Inspect = Command.make('SpatialNavigationInspect', { args: { index: Schema.Int } }, ({ index }) =>
    Effect.gen(function* () {
        const found = yield* lookup(index);
        const { redirect, focus } = yield* Html.Host.useSync((host) => {
            const widgets = Option.match(found, { onNone: () => Array.empty<HTMLElement>(), onSome: (node) => widgetsOf(host, node) });
            const lone = direct(widgets);
            const hit = Array.findFirst(
                Record.toEntries({
                    within: widgets.some((el) => el.matches(':has(:focus)')),
                    widget: Option.isSome(lone),
                    entered: widgets.some((el) => el.matches(':focus')),
                    item: widgets.length === 0,
                }),
                ([, ok]) => ok,
            );
            return {
                redirect: Option.filter(lone, () => Option.exists(found, (node) => node.matches(':focus'))),
                focus: Option.match(hit, { onNone: () => 'cell' as const, onSome: ([m]) => m }),
            };
        });
        return yield* Option.match(redirect, {
            onNone: () => Effect.succeed(Message.Rested({ index, focus })),
            onSome: (target) => reach(target).pipe(Effect.as(Component.noop)),
        });
    }),
);

const SpatialNavigation = Object.assign(
    Html.component({ name: 'SpatialNavigation', props: Schema.Struct({ focused: Schema.Int }), model: Schema.Struct({ focused: Schema.Int, focus: Focus }), message: Message, events: Events }).make({
        init: ($) => $.set({ focused: $.props.focused, focus: 'item' }).run(Inspect.make({ index: $.props.focused })),
        onPropsChange: (props, prev) => (props.focused === prev.focused ? undefined : Message.Placed({ index: props.focused })),
        update: {
            Pressed: ($, { move: key }) => $.run(Step.make({ move: key, at: $.model.focused })),
            Crossed: ($, { crossing }) => $.run(Cross.make({ crossing, at: $.model.focused })),
            Focused: ($, args) => $.run(Inspect.make(args)),
            Rested: ($, { index, focus }) => $.set({ focused: index, focus }).emit(...(index === $.model.focused ? [] : [Events.Moved({ index })])),
            Placed: ($, { index }) => $.evolve({ focused: index }).run(Inspect.make({ index })),
            Activated: ($) => $.emit(Events.Activated({ index: $.model.focused })),
        },
        parts: (p, model) => {
            const holds = (index: number, holder: (typeof MODES)[keyof typeof MODES]['holder']) => (index === model.focused && MODES[model.focus].holder === holder ? '0' : '-1');
            return {
                grid: p.part('div', (b) => b.attr('data-spatial-navigation-grid', '').on('keydown', keyHandlers[model.focus], { preventDefault: true })),
                item: p.part('div', (b, index: number) =>
                    b
                        .ref(Item.at(index))
                        .attrs({ 'data-spatial-navigation-item': '', tabindex: holds(index, 'item') })
                        .on('focus', Message.Focused({ index })),
                ),
                widget: p.part((b, index: number) => b.attrs({ 'data-spatial-navigation-widget': '', tabindex: holds(index, 'widget') }).on('focusin', Message.Focused({ index }))),
            };
        },
    }),
    { Move, move },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialNavigation };
