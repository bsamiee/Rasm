import { Array, Equal, Equivalence, Function, Number, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard } from 'effect/ui/html';
import { DirectionProvider, ListNavigation } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIGITS = { minimum: 1, maximum: 9 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Gap = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Point = { x: Schema.Finite, y: Schema.Finite };

const Pointer = Schema.TaggedUnion({ Idle: {}, Resting: Point, Armed: {} });

const lock = (pointer: typeof Pointer.Type) => (Pointer.guards.Armed(pointer) ? Pointer.cases.Idle.make({}) : pointer);

const Sources = { keyboard: Function.flow(lock, Option.some), pointer: Option.liftPredicate(Pointer.guards.Armed) };

const Edges = {
    start: { direction: -1, pick: Array.head<string>, count: 'beforeCount', label: 'previousItems' },
    end: { direction: 1, pick: Array.last<string>, count: 'afterCount', label: 'nextItems' },
} as const;

class WindowRange extends Schema.Opaque<WindowRange>()(Schema.Struct(Struct.Record(['start', 'end', 'beforeCount', 'afterCount'], Schema.Natural))) {}

const Modes = {
    'spatial-anchor': {
        start: (centered: number, { active, slots, previous }: { readonly active: number; readonly slots: number; readonly previous?: WindowRange | undefined }) =>
            previous !== undefined && previous.end - previous.start === slots ? Number.clamp(previous.start, { minimum: active - slots + 1, maximum: active }) : centered,
        anchor: (_center: number | undefined, middle: number) => middle,
    },
    'center-locked': { start: (centered: number) => centered, anchor: (center: number | undefined, middle: number) => center ?? middle },
};

class Layout extends Schema.Opaque<Layout>()(
    Schema.Struct({
        heroWidth: Schema.Finite.check(Schema.isGreaterThan(0)),
        neighborScale: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMinimum: true })),
        heroGap: Gap,
        outerGap: Gap,
        coupledGap: Schema.optionalKey(Gap),
        mode: Schema.Literals(Struct.keys(Modes)),
        slots: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)),
    }),
) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ activeId: Schema.Option(Schema.String), previousIds: Schema.Array(Schema.String), window: WindowRange, pointer: Pointer })) {}

const Action = UiSchema.TaggedEnum({
    Stepped: { delta: Schema.Int },
    Paged: { direction: Schema.Literals([-1, 1]) },
    Jumped: { ordinal: Schema.Int.check(Schema.isBetween(DIGITS)) },
    JumpedEdge: { edge: Schema.Literals(Struct.keys(Edges)) },
    Selected: { id: Schema.String, source: Schema.Literals(Struct.keys(Sources)) },
    PointerMoved: Point,
    Activated: { id: Schema.String },
    ActivatedCurrent: {},
    Synced: { activeId: Schema.optional(Schema.String) },
});

const Selection = Schema.Struct({ id: Schema.String, index: Schema.Int });

const ItemRef = Html.ref('FocusStripItem', 'div');

// --- [OPERATIONS] ----------------------------------------------------------------------

const Axes = Record.map(
    {
        horizontal: { mirror: { ltr: false, rtl: true }, scroll: Option.none<Html.ScrollOptions>(), geometry: Function.identity<Html.Style> },
        vertical: { mirror: { ltr: false, rtl: false }, scroll: Option.some<Html.ScrollOptions>({ block: 'nearest', inline: 'nearest' }), geometry: Function.constant<Html.Style>({}) },
    },
    ({ mirror, scroll, geometry }, orientation) =>
        Record.map(mirror, (rtl) => {
            const { previous, next } = ListNavigation.arrowKeys(orientation, rtl);
            return {
                rtl,
                scroll,
                geometry,
                keys: HtmlKeyboard.shortcuts([
                    { key: previous, repeat: true, message: Action.Stepped({ delta: -1 }) },
                    { key: next, repeat: true, message: Action.Stepped({ delta: 1 }) },
                    ...Record.collect(
                        {
                            PageUp: Action.Paged({ direction: Edges.start.direction }),
                            PageDown: Action.Paged({ direction: Edges.end.direction }),
                            Home: Action.JumpedEdge({ edge: 'start' }),
                            End: Action.JumpedEdge({ edge: 'end' }),
                            Enter: Action.ActivatedCurrent(),
                            ' ': Action.ActivatedCurrent(),
                        },
                        (key, message) => ({ key, message }),
                    ),
                    ...Array.range(DIGITS.minimum, DIGITS.maximum).map((ordinal) => ({ key: `${ordinal}`, mod: true, message: Action.Jumped({ ordinal }) })),
                ]),
            };
        }),
);

const sameIds = Array.makeEquivalence(Equivalence.mapInput(Equivalence.String, (item: { readonly id: string }) => item.id));

const indexOf = (ids: Iterable<string>, id: Option.Option<string>) => Option.flatMap(id, (current) => Array.findFirstIndex(ids, (each) => each === current));

const activeIndex = Function.flow(
    indexOf,
    Option.getOrElse(() => 0),
);

const window = ({ count, active, slots, mode = 'spatial-anchor', previous }: { readonly count: number; readonly active: number; readonly slots: number; readonly mode?: Layout['mode'] | undefined; readonly previous?: WindowRange | undefined }): WindowRange => {
    const total = Number.max(0, count);
    const width = Number.max(1, slots);
    const focus = Number.clamp(active, { minimum: 0, maximum: Number.max(0, total - 1) });
    const start = Number.clamp(Modes[mode].start(focus - Math.floor(width / 2), { active: focus, slots: width, previous }), { minimum: 0, maximum: Number.max(0, total - width) });
    const end = Number.min(total, start + width);
    return WindowRange.make({ start, end, beforeCount: start, afterCount: total - end });
};

const empty = State.make({ activeId: Option.none(), previousIds: [], window: window({ count: 0, active: 0, slots: 1 }), pointer: Pointer.cases.Idle.make({}) });

const place = (spec: Layout, { count, active, rtl = false, coupled, window: given }: { readonly count: number; readonly active: number; readonly window?: WindowRange | undefined; readonly rtl?: boolean | undefined; readonly coupled?: ((l: number, r: number) => boolean) | undefined }) => {
    const settle = (value: number) => Number.round(value, 3) + 0;
    const range = given ?? window({ count, active, slots: spec.slots, mode: spec.mode });
    const indices = Array.makeBy(Number.max(0, range.end - range.start), (slot) => range.start + slot);
    const [totalWidth, centers] = Array.mapAccum(indices, 0, (cursor, index, slot) => {
        const adjacent = index - 1 === active || index === active ? spec.heroGap : spec.outerGap;
        const gap = slot > 0 && coupled?.(index - 1, index) === true ? (spec.coupledGap ?? spec.outerGap) : adjacent;
        const startX = slot === 0 ? 0 : cursor + gap;
        const width = index === active ? spec.heroWidth : spec.heroWidth * spec.neighborScale;
        return [startX + width, startX + width / 2] as const;
    });
    const anchor = Modes[spec.mode].anchor(centers[active - range.start], totalWidth / 2);
    const items = Array.zipWith(indices, centers, (index, center) => ({
        index,
        slot: index - range.start,
        x: settle((center - anchor) * (rtl ? -1 : 1)),
        scale: index === active ? 1 : spec.neighborScale,
        active: index === active,
    }));
    const couplings = UndefinedOr.match(coupled, {
        onUndefined: () => [],
        onDefined: (joined) =>
            Array.window(items, 2)
                .values()
                .filter(([l, r]) => joined(l.index, r.index))
                .map(([l, r]) => {
                    const low = Number.min(l.x - (spec.heroWidth * l.scale) / 2, r.x - (spec.heroWidth * r.scale) / 2);
                    const high = Number.max(l.x + (spec.heroWidth * l.scale) / 2, r.x + (spec.heroWidth * r.scale) / 2);
                    return { leftIndex: l.index, rightIndex: r.index, leftSlot: l.slot, rightSlot: r.slot, centerX: settle((low + high) / 2), width: settle(Number.max(0, high - low)) };
                })
                .toArray(),
    });
    return { totalWidth: settle(totalWidth), heroX: items[active - range.start]?.x ?? 0, items, couplings };
};

const reconcile = (ids: readonly string[], activeId: Option.Option<string>, previousIds: readonly string[]): Option.Option<string> =>
    activeId.pipe(
        Option.flatMap((current) => Option.liftPredicate(current, (id) => ids.includes(id)).pipe(Option.orElse(() => Option.flatMap(indexOf(previousIds, Option.some(current)), (at) => Array.get(ids, Number.min(at, ids.length - 1)))))),
        Option.orElse(() => Array.head(ids)),
    );

const step = (ids: readonly string[], { activeId, delta, wrap = false }: { readonly activeId: Option.Option<string>; readonly delta: number; readonly wrap?: boolean | undefined }): Option.Option<string> => {
    const target = activeIndex(ids, activeId) + delta;
    return Array.get(ids, wrap ? ((target % ids.length) + ids.length) % ids.length : Number.clamp(target, { minimum: 0, maximum: ids.length - 1 }));
};

const reduce = (state: State, action: typeof Action.Type, { ids, slots, mode, wrap = false }: { readonly ids: readonly string[]; readonly slots: number; readonly mode: Layout['mode']; readonly wrap?: boolean | undefined }): State => {
    const locked = lock(state.pointer);
    const apply = (activeId: Option.Option<string>, pointer: typeof Pointer.Type) => State.make({ activeId, previousIds: ids, window: window({ count: ids.length, active: activeIndex(ids, activeId), slots, mode, previous: state.window }), pointer });
    const move = (found: Option.Option<string>, pointer: Option.Option<typeof Pointer.Type> = Option.some(locked)) => Option.match(Option.all([found, pointer]), { onNone: () => state, onSome: ([id, next]) => apply(Option.some(id), next) });
    const present = (id: string) => Option.liftPredicate(id, (candidate) => ids.includes(candidate));
    return Action.match(action, {
        Synced: ({ activeId }) => apply(reconcile(ids, Option.firstSomeOf([Option.fromUndefinedOr(activeId), state.activeId]), state.previousIds), state.pointer),
        Stepped: ({ delta }) => apply(step(ids, { activeId: state.activeId, delta, wrap }), locked),
        Paged: ({ direction }) => apply(step(ids, { activeId: state.activeId, delta: direction * Number.max(1, slots) }), locked),
        Jumped: ({ ordinal }) => move(Array.get(ids, ordinal - 1)),
        JumpedEdge: ({ edge }) => move(Edges[edge].pick(ids)),
        Selected: ({ id, source }) => move(present(id), Sources[source](state.pointer)),
        PointerMoved: ({ x, y }) =>
            Pointer.match(state.pointer, {
                Idle: () => State.make({ ...state, pointer: Pointer.cases.Resting.make({ x, y }) }),
                Resting: (rest) => (rest.x === x && rest.y === y ? state : State.make({ ...state, pointer: Pointer.cases.Armed.make({}) })),
                Armed: () => state,
            }),
        Activated: ({ id }) => move(present(id), Option.some(state.pointer)),
        ActivatedCurrent: () => state,
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusStrip = {
    Layout,
    Window: WindowRange,
    Pointer,
    State,
    Action,
    empty,
    place,
    window,
    reconcile,
    step,
    reduce,
    slotsFor: ({
        availableWidth,
        heroWidth,
        neighborScale,
        padding = 0,
        gap,
        bounds,
    }: {
        readonly availableWidth: number;
        readonly heroWidth: number;
        readonly neighborScale: number;
        readonly padding?: number | undefined;
        readonly gap: number;
        readonly bounds: { readonly minimum: number; readonly maximum: number };
    }): number => Number.clamp(Math.floor((availableWidth - padding - heroWidth) / (heroWidth * neighborScale + gap)) + 1, bounds),
    of: <A, I>(itemCodec: Schema.Codec<A, I>) => {
        const Events = UiSchema.TaggedEnum({
            Activated: { id: Schema.String, value: itemCodec, index: Schema.Int },
            SelectionChanged: { selection: Schema.Option(Selection) },
            WindowChanged: WindowRange.fields,
        });
        const props = Schema.Struct({
            items: Schema.Array(Schema.Struct({ id: Schema.String, value: itemCodec, label: Schema.String })),
            activeId: Schema.optional(Schema.String),
            label: Schema.String,
            layout: Layout,
            orientation: Schema.optional(ListNavigation.Orientation),
            wrap: Schema.optional(Schema.Boolean),
        });
        return Html.component({ name: 'FocusStrip', props, model: State, message: Action, events: Events, reads: { locale: { provider: Messages.Locale, optional: true }, direction: { provider: DirectionProvider, optional: true } } }).make({
            init: ($) =>
                reduce(empty, Action.Synced({ activeId: $.props.activeId }), {
                    ids: $.props.items.map(Struct.get('id')),
                    slots: $.props.layout.slots,
                    mode: $.props.layout.mode,
                }),
            onPropsChange: (next, prev) => (next.activeId === prev.activeId && next.layout.slots === prev.layout.slots && next.layout.mode === prev.layout.mode && sameIds(next.items, prev.items) ? undefined : Action.Synced({ activeId: next.activeId })),
            update: ($, message) => {
                const axis = Axes[$.props.orientation ?? 'horizontal'][Messages.direction($.reads)];
                const ids = $.props.items.map(Struct.get('id'));
                const state = reduce($.model, message, { ids, slots: $.props.layout.slots, mode: $.props.layout.mode, wrap: $.props.wrap });
                const moved = Option.liftPredicate(state.activeId, Predicate.not(Equal.equals($.model.activeId)));
                const activated = Option.flatMap(Action.matchOrElse(message, { Activated: ({ id }) => Option.some(id), ActivatedCurrent: () => state.activeId }, Option.none<string>), (id) => Array.findFirstWithIndex($.props.items, (e) => e.id === id));
                return $.set(state)
                    .emit(
                        ...Array.getSomes([
                            Option.map(moved, (id) => Events.SelectionChanged({ selection: Option.all({ id, index: indexOf(ids, id) }) })),
                            Option.map(Option.liftPredicate(state.window, Predicate.not(Equal.equals($.model.window))), Events.WindowChanged),
                            Option.map(activated, ([e, index]) => Events.Activated({ id: e.id, value: e.value, index })),
                        ]),
                    )
                    .run(
                        ...Option.all([axis.scroll, Option.flatten(moved)]).pipe(
                            Option.map(([options, id]) => HtmlCommand.ScrollIntoView.make({ ref: ItemRef.at(id), options }).pipe(Command.asNoop)),
                            Option.toArray,
                        ),
                    );
            },
            parts: (p, model) => {
                const { items, label, layout, orientation = 'horizontal' } = p.props;
                const { beforeCount, afterCount } = model.window;
                const axis = Axes[orientation][Messages.direction(p.reads)];
                const messages = Messages.builtin(p.reads.locale);
                const active = activeIndex(items.values().map(Struct.get('id')), model.activeId);
                const placed = place(layout, { count: items.length, active, window: model.window, rtl: axis.rtl });
                const visible = Array.filterMap(placed.items, (slot) => Result.map(Result.fromNullishOr(items[slot.index], Function.constVoid), (e) => ({ ...slot, ...e })));
                const overflow = (edge: keyof typeof Edges) => {
                    const count = model.window[Edges[edge].count];
                    return p.part('button', (b) =>
                        b.attrs({ type: 'button', 'aria-label': messages[Edges[edge].label], 'data-focus-strip-overflow': edge, 'data-count': `${count}`, ...(count === 0 ? { 'aria-hidden': 'true', tabindex: '-1', disabled: '' } : { tabindex: '0' }) }).on('click', Action.Paged({ direction: Edges[edge].direction })),
                    );
                };
                return {
                    items: visible,
                    window: model.window,
                    active: Array.findFirst(visible, Struct.get('active')),
                    heroX: placed.heroX,
                    totalWidth: placed.totalWidth,
                    root: p.part('div', (b) => {
                        const root = b
                            .attrs({
                                role: 'listbox',
                                tabindex: '0',
                                'aria-orientation': orientation,
                                'aria-label': label,
                                'aria-activedescendant': Option.match(model.activeId, { onNone: () => undefined, onSome: (id) => p.id('item', id) }),
                                'data-focus-strip': '',
                                'data-orientation': orientation,
                                'data-overflow-start': beforeCount > 0 ? `${beforeCount}` : undefined,
                                'data-overflow-end': afterCount > 0 ? `${afterCount}` : undefined,
                            })
                            .style({ '--active': `${active}`, ...axis.geometry({ '--hero-width': `${layout.heroWidth}px`, '--hero-x': `${placed.heroX}px`, '--strip-width': `${placed.totalWidth}px` }) })
                            .on('keydown', axis.keys, { preventDefault: true });
                        return Pointer.guards.Armed(model.pointer) ? root : root.on('pointermove', ({ x, y }) => Action.PointerMoved({ x, y }));
                    }),
                    item: p.part('div', (b, entry: (typeof visible)[number]) =>
                        b
                            .ref(ItemRef.at(entry.id))
                            .attrs({ id: p.id('item', entry.id), role: 'option', 'aria-selected': `${entry.active}`, 'aria-label': entry.label, 'data-focus-strip-item': '', 'data-active': entry.active ? '' : undefined })
                            .style({ '--slot': `${entry.slot}`, ...axis.geometry({ '--item-x': `${entry.x}px`, '--item-scale': `${entry.scale}` }) })
                            .on('pointerenter', () => Action.Selected({ id: entry.id, source: 'pointer' }))
                            .on('click', Action.Activated({ id: entry.id })),
                    ),
                    overflowStart: overflow('start'),
                    overflowEnd: overflow('end'),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusStrip };
