import { Array, Effect, Iterable, Number, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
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

const MODES = { item: { holder: 'item', moves: true, activates: true }, cell: { holder: 'item', moves: true, cross: 'enter' }, widget: { holder: 'widget', moves: true }, entered: { holder: 'widget', cross: 'exit' }, within: { holder: 'widget' } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

type Edges = Pick<Html.Rect, 'top' | 'right' | 'bottom' | 'left'>;

const nearest = (rects: readonly Edges[], scoreAt: (candidate: Edges) => number | undefined) =>
    rects.reduce<{ readonly index: number; readonly score: number } | undefined>((best, rect, index) => {
        const score = scoreAt(rect);
        return score !== undefined && (best === undefined || Number.Order(score, best.score) < 0) ? { index, score } : best;
    }, undefined)?.index;

const toward =
    (axis: 'x' | 'y', sign: 1 | -1) =>
    (rects: readonly Edges[], origin: Edges, { scoring }: { readonly scoring: Partial<Record<keyof typeof DEFAULT_SCORING, number>> }) => {
        const [start, end, low, high, weight] = axis === 'x' ? (['left', 'right', 'top', 'bottom', scoring.crossWeightX ?? DEFAULT_SCORING.crossWeightX] as const) : (['top', 'bottom', 'left', 'right', scoring.crossWeightY ?? DEFAULT_SCORING.crossWeightY] as const);
        const size = origin[high] - origin[low];
        const overlapWeight = scoring.alignmentWeight ?? DEFAULT_SCORING.alignmentWeight;
        return nearest(rects, (rect) => {
            const gap = sign > 0 ? rect[start] - origin[end] : origin[start] - rect[end];
            const apart = Number.max(0, Number.max(rect[low] - origin[high], origin[low] - rect[high]));
            const overlap = Number.max(0, Number.min(rect[high], origin[high]) - Number.max(rect[low], origin[low]));
            return gap >= 0 ? Math.hypot(gap, apart) + (apart + size / 2) * weight - (size > 0 ? (overlap / size) * overlapWeight : 0) : undefined;
        });
    };

const rowEdge =
    (edge: 'start' | 'end') =>
    (rects: readonly Edges[], origin: Edges, { rtl }: { readonly rtl: boolean }) => {
        const side = (edge === 'end') === rtl ? 'left' : 'right';
        const sign = side === 'left' ? 1 : -1;
        return nearest(rects, (rect) => (Number.min(rect.bottom, origin.bottom) - Number.max(rect.top, origin.top) > 0 ? rect[side] * sign : undefined));
    };

const moves = {
    left: { key: 'ArrowLeft', ctrl: false, find: toward('x', -1) },
    right: { key: 'ArrowRight', ctrl: false, find: toward('x', 1) },
    up: { key: 'ArrowUp', ctrl: false, find: toward('y', -1) },
    down: { key: 'ArrowDown', ctrl: false, find: toward('y', 1) },
    rowStart: { key: 'Home', ctrl: false, find: rowEdge('start') },
    rowEnd: { key: 'End', ctrl: false, find: rowEdge('end') },
    gridStart: { key: 'Home', ctrl: true, find: () => 0 },
    gridEnd: { key: 'End', ctrl: true, find: (rects: readonly Edges[]) => rects.length - 1 },
};

const crossings = { enter: { keys: ['Enter', 'F2'], pick: (_item: HTMLElement, widgets: () => Iterable<HTMLElement>) => Option.fromIterable(widgets()) }, exit: { keys: ['Escape'], pick: Option.some<HTMLElement> } };

// --- [MODELS] --------------------------------------------------------------------------

const Move = Schema.Literals(Struct.keys(moves));
const Focus = Schema.Literals(Struct.keys(MODES));
const Crossing = Schema.Literals(Struct.keys(crossings));
const Message = UiSchema.TaggedEnum({ Pressed: { move: Move }, Crossed: { crossing: Crossing }, Focused: { index: Schema.Int }, Rested: { index: Schema.Int, focus: Focus }, Placed: { index: Schema.Int }, Activated: {} });
const Events = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Activated: { index: Schema.Int } });
const Item = Html.ref('SpatialNavigationItem', 'div');

const moveKeys = Move.literals.map((move) => ({ ...Struct.pick(moves[move], ['key', 'ctrl']), repeat: true, message: Message.Pressed({ move }) }));
const activateKeys = ['Enter', ' '].map((key) => ({ key, shift: false, message: Message.Activated() }));

const keyHandlers = Record.map(MODES, (m) => HtmlKeyboard.shortcuts([...('moves' in m ? moveKeys : []), ...('activates' in m ? activateKeys : []), ...('cross' in m ? crossings[m.cross].keys.map((key) => ({ key, whileTyping: true, message: Message.Crossed({ crossing: m.cross }) })) : [])]));

const measured = <A>(host: { readonly measure: (el: Element) => Html.Rect }, node: Element, mark: string, project: (element: HTMLElement, rect: Html.Rect) => A) =>
    Iterable.filterMap(node.querySelectorAll<HTMLElement>(`[${mark}]`), (el) => {
        const rect = el.matches(':disabled') ? undefined : host.measure(el);
        return rect !== undefined && rect.width > 0 && rect.height > 0 ? Result.succeed(project(el, rect)) : Result.failVoid;
    });

const widgetsOf = (host: { readonly measure: (el: Element) => Html.Rect }, node: Element) => measured(host, node, 'data-spatial-navigation-widget', (element) => element);

const direct = ([first, second]: readonly HTMLElement[]) => Option.liftPredicate(first, (element): element is HTMLElement => element !== undefined && second === undefined && !element.matches(INTERACTIVE_WIDGET_SELECTOR));

const move = (rects: readonly Edges[], at: number, request: typeof Move.Type | { readonly key: typeof Move.Type; readonly rtl?: boolean | undefined; readonly scoring?: Partial<Record<keyof typeof DEFAULT_SCORING, number>> | undefined }): Option.Option<number> => {
    const { key, rtl = false, scoring = {} } = typeof request === 'string' ? { key: request } : request;
    return Option.fromUndefinedOr(rects[at]).pipe(
        Option.flatMapNullishOr((origin) => moves[key].find(rects, origin, { rtl, scoring })),
        Option.filter((index) => index !== at),
    );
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
        const entries = grid === null ? [] : Array.fromIterable(measured(host, grid, 'data-spatial-navigation-item', (element, rect) => ({ element, rect })));
        const pos = entries.findIndex(({ element }) => element === from);
        const hit = grid === null || pos === -1 ? Option.none() : move(entries.map(Struct.get('rect')), pos, { key, rtl: grid.matches(':dir(rtl)') }).pipe(Option.flatMap((i) => Array.get(entries, i)));
        return Option.map(hit, ({ element }) => direct(Array.fromIterable(Iterable.take(widgetsOf(host, element), 2))).pipe(Option.getOrElse(() => element)));
    }),
);

const Cross = Command.make('SpatialNavigationCross', { args: { crossing: Crossing, at: Schema.Int } }, ({ crossing, at }) => focusFrom(at, (host, node) => crossings[crossing].pick(node, () => widgetsOf(host, node))));

const Inspect = Command.make('SpatialNavigationInspect', { args: { index: Schema.Int } }, ({ index }) =>
    Effect.gen(function* () {
        const found = yield* lookup(index);
        const { redirect, focus } = yield* Html.Host.useSync((host) => {
            const widgets = Option.match(found, { onNone: Array.empty<HTMLElement>, onSome: (node) => Array.fromIterable(widgetsOf(host, node)) });
            const lone = direct(widgets);
            const hit = Array.findFirst(Record.toEntries({ within: widgets.some((el) => el.matches(':has(:focus)')), widget: Option.isSome(lone), entered: widgets.some((el) => el.matches(':focus')), item: widgets.length === 0 }), ([, ok]) => ok);
            return { redirect: Option.exists(found, (node) => node.matches(':focus')) ? lone : Option.none(), focus: Option.match(hit, { onNone: () => 'cell' as const, onSome: ([m]) => m }) };
        });
        return yield* Option.match(redirect, { onNone: () => Effect.succeed(Message.Rested({ index, focus })), onSome: (target) => reach(target).pipe(Effect.as(Component.noop)) });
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
