import { Array, Function, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard } from 'effect/ui/html';
import { DirectionProvider, ListNavigation } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [MODELS] --------------------------------------------------------------------------

const Fin = Schema.Finite;

const Ge = (minimum: number) => Schema.isGreaterThanOrEqualTo(minimum);

const Ge0 = Fin.check(Ge(0));

const Int0 = Schema.Int.check(Ge(0));

const Mode = Schema.Literals(['spatial-anchor', 'center-locked']);

const Pointer = Schema.TaggedUnion({ Idle: {}, Resting: { x: Fin, y: Fin }, Armed: {} });

class WindowRange extends Schema.Opaque<WindowRange>()(Schema.Struct({ start: Int0, end: Int0, beforeCount: Int0, afterCount: Int0 })) {}

class Layout extends Schema.Opaque<Layout>()(
    Schema.Struct({
        heroWidth: Fin.check(Schema.isGreaterThan(0)),
        neighborScale: Fin.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMinimum: true })),
        heroGap: Ge0,
        outerGap: Ge0,
        coupledGap: Schema.optionalKey(Ge0),
        mode: Mode,
        slots: Schema.Int.check(Ge(1)),
    }),
) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ activeId: Schema.Option(Schema.String), previousIds: Schema.Array(Schema.String), window: WindowRange, pointer: Pointer })) {}

const Action = UiSchema.TaggedEnum({
    Stepped: { delta: Schema.Int },
    Paged: { direction: Schema.Literals([-1, 1]) },
    Jumped: { ordinal: Schema.Int },
    JumpedEdge: { edge: Schema.Literals(['start', 'end']) },
    Selected: { id: Schema.String, source: Schema.Literals(['keyboard', 'pointer']) },
    PointerMoved: { x: Fin, y: Fin },
    Activated: { id: Schema.String },
    ActivatedCurrent: {},
    Synced: { activeId: Schema.optional(Schema.String) },
});

const ItemRef = Html.ref('FocusStripItem', 'div');

// --- [OPERATIONS] ----------------------------------------------------------------------

const KEY_HANDLERS = Record.map({ horizontal: ['ArrowLeft', 'ArrowRight'] as const, vertical: ['ArrowUp', 'ArrowDown'] as const }, ([prev, next]) =>
    HtmlKeyboard.shortcuts([
        { key: prev, repeat: true, message: Action.Stepped({ delta: -1 }) },
        { key: next, repeat: true, message: Action.Stepped({ delta: 1 }) },
        ...Record.collect(
            {
                PageUp: Action.Paged({ direction: -1 }),
                PageDown: Action.Paged({ direction: 1 }),
                Home: Action.JumpedEdge({ edge: 'start' }),
                End: Action.JumpedEdge({ edge: 'end' }),
                Enter: Action.ActivatedCurrent(),
                ' ': Action.ActivatedCurrent(),
            },
            (key, message) => ({ key, message }),
        ),
        ...Array.range(1, 9).map((ordinal) => ({ key: `${ordinal}`, mod: true, message: Action.Jumped({ ordinal }) })),
    ]),
);

const isJumpOrdinal = Number.between({ minimum: 1, maximum: 9 });

const indexOf = (ids: readonly string[], id: Option.Option<string>): number => Option.match(id, { onNone: () => -1, onSome: (cur) => ids.indexOf(cur) });

const window = ({ count, active, slots, mode = 'spatial-anchor', previous }: { readonly count: number; readonly active: number; readonly slots: number; readonly mode?: typeof Mode.Type | undefined; readonly previous?: WindowRange | undefined }): WindowRange => {
    const safeCount = Number.max(0, count);
    const safeSlots = Number.max(1, slots);
    const clamped = safeCount === 0 ? 0 : Number.clamp(active, { minimum: 0, maximum: safeCount - 1 });
    const raw = mode === 'center-locked' || previous === undefined || previous.end - previous.start !== safeSlots ? clamped - Math.floor(safeSlots / 2) : Number.clamp(previous.start, { minimum: clamped - safeSlots + 1, maximum: clamped });
    const start = safeCount <= safeSlots ? 0 : Number.clamp(raw, { minimum: 0, maximum: Number.max(0, safeCount - safeSlots) });
    const end = Number.min(safeCount, start + safeSlots);
    return WindowRange.make({ start, end, beforeCount: start, afterCount: safeCount - end });
};

const place = (spec: Layout, opts: { readonly count: number; readonly active: number; readonly window?: WindowRange | undefined; readonly rtl?: boolean | undefined; readonly coupled?: ((l: number, r: number) => boolean) | undefined }) => {
    const { count, active, rtl = false, coupled } = opts;
    const range = opts.window ?? window({ count, active, slots: spec.slots, mode: spec.mode });
    const indices = Array.makeBy(Number.max(0, range.end - range.start), (slot) => range.start + slot);
    const [totalWidth, centers] = Array.mapAccum(indices, 0, (cursor, index, slot) => {
        const prev = indices[slot - 1];
        const baseGap = prev === active || index === active ? spec.heroGap : spec.outerGap;
        const gap = prev !== undefined && coupled?.(prev, index) === true ? (spec.coupledGap ?? spec.outerGap) : baseGap;
        const startX = prev === undefined ? 0 : cursor + gap;
        const width = index === active ? spec.heroWidth : spec.heroWidth * spec.neighborScale;
        return [startX + width, startX + width / 2] as const;
    });
    const activeSlot = indices.indexOf(active);
    const anchor = spec.mode === 'center-locked' && activeSlot !== -1 ? (centers[activeSlot] ?? totalWidth / 2) : totalWidth / 2;
    const items = Array.zipWith(indices, centers, (index, center) => ({
        index,
        slot: index - range.start,
        x: Number.round((center - anchor) * (rtl ? -1 : 1), 3) + 0,
        scale: index === active ? 1 : spec.neighborScale,
        active: index === active,
    }));
    const couplings = Array.filterMap(coupled === undefined ? [] : Array.window(items, 2), ([l, r]) => {
        const low = Number.min(l.x - (spec.heroWidth * l.scale) / 2, r.x - (spec.heroWidth * r.scale) / 2);
        const high = Number.max(l.x + (spec.heroWidth * l.scale) / 2, r.x + (spec.heroWidth * r.scale) / 2);
        return coupled?.(l.index, r.index) === true ? Result.succeed({ leftIndex: l.index, rightIndex: r.index, leftSlot: l.slot, rightSlot: r.slot, centerX: Number.round((low + high) / 2, 3) + 0, width: Number.round(Number.max(0, high - low), 3) + 0 }) : Result.failVoid;
    });
    return { totalWidth: Number.round(totalWidth, 3) + 0, heroX: activeSlot === -1 ? 0 : (items[activeSlot]?.x ?? 0), items, couplings };
};

const reconcile = (ids: readonly string[], activeId: Option.Option<string>, previousIds: readonly string[]): Option.Option<string> =>
    Array.match(ids, {
        onEmpty: Option.none,
        onNonEmpty: (present) => {
            const presentSet = new Set(present);
            return Option.some(
                activeId.pipe(
                    Option.flatMap((current) => (presentSet.has(current) ? Option.some(current) : Array.findFirstIndex(previousIds, (id) => id === current).pipe(Option.flatMap((prevIndex) => Array.get(present, Number.min(prevIndex, present.length - 1)))))),
                    Option.getOrElse(() => Array.headNonEmpty(present)),
                ),
            );
        },
    });

const step = (ids: readonly string[], { activeId, delta, rtl = false, wrap = false }: { readonly activeId: Option.Option<string>; readonly delta: number; readonly rtl?: boolean | undefined; readonly wrap?: boolean | undefined }): Option.Option<string> =>
    Array.match(ids, {
        onEmpty: Option.none,
        onNonEmpty: (present) => {
            const cur = Option.match(activeId, { onNone: () => 0, onSome: (id) => Number.max(0, present.indexOf(id)) });
            const d = rtl ? -delta : delta;
            const offset = wrap ? (((cur + d) % present.length) + present.length) % present.length : Number.clamp(cur + d, { minimum: 0, maximum: present.length - 1 });
            const target = d === -1 || d === 1 ? ListNavigation.step(cur, present.length - 1, d, wrap ? 'wrap' : 'none') : offset;
            return Array.get(present, target);
        },
    });

const reduce = (state: State, action: typeof Action.Type, { ids, slots, mode, rtl = false, wrap = false }: { readonly ids: readonly string[]; readonly slots: number; readonly mode: typeof Mode.Type; readonly rtl?: boolean | undefined; readonly wrap?: boolean | undefined }) => {
    const locked = Pointer.guards.Armed(state.pointer) ? Pointer.cases.Idle.make({}) : state.pointer;
    const apply = (nextActive: Option.Option<string>, pointer: typeof Pointer.Type, previousIds = ids) => {
        const activeIndex = indexOf(ids, nextActive);
        const nextWindow = window({ count: ids.length, active: Number.max(0, activeIndex), slots, mode, previous: state.window });
        const windowChanged = nextWindow.start !== state.window.start || nextWindow.end !== state.window.end || nextWindow.beforeCount !== state.window.beforeCount || nextWindow.afterCount !== state.window.afterCount;
        return { state: State.make({ activeId: nextActive, previousIds, window: nextWindow, pointer }), activeIndex, selectionChanged: Option.getOrUndefined(nextActive) !== Option.getOrUndefined(state.activeId), windowChanged };
    };
    const unchanged = (nextState = state) => ({ state: nextState, activeIndex: indexOf(ids, nextState.activeId), selectionChanged: false, windowChanged: false });
    return Action.match(action, {
        Synced: ({ activeId }) => apply(reconcile(ids, activeId === undefined ? state.activeId : Option.some(activeId), state.previousIds), state.pointer, ids),
        Stepped: ({ delta }) => apply(step(ids, { activeId: state.activeId, delta, rtl, wrap }), locked),
        Paged: ({ direction }) => apply(step(ids, { activeId: state.activeId, delta: direction * Number.max(1, slots), wrap: false }), locked),
        Jumped: ({ ordinal }) => Option.match(isJumpOrdinal(ordinal) ? Array.get(ids, ordinal - 1) : Option.none(), { onNone: () => unchanged(), onSome: (id) => apply(Option.some(id), locked) }),
        JumpedEdge: ({ edge }) => Option.match(edge === 'start' ? Array.head(ids) : Array.last(ids), { onNone: () => unchanged(), onSome: (id) => apply(Option.some(id), locked) }),
        Selected: ({ id, source }) => ((source === 'keyboard' || Pointer.guards.Armed(state.pointer)) && ids.includes(id) ? apply(Option.some(id), source === 'keyboard' ? locked : state.pointer) : unchanged()),
        PointerMoved: ({ x, y }) =>
            Pointer.match(state.pointer, {
                Idle: () => unchanged(State.make({ ...state, pointer: Pointer.cases.Resting.make({ x, y }) })),
                Resting: (prev) => (prev.x === x && prev.y === y ? unchanged() : unchanged(State.make({ ...state, pointer: Pointer.cases.Armed.make({}) }))),
                Armed: () => unchanged(),
            }),
        Activated: ({ id }) => (ids.includes(id) ? apply(Option.some(id), state.pointer) : unchanged()),
        ActivatedCurrent: () => unchanged(),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusStrip = {
    Layout,
    Window: WindowRange,
    Pointer,
    State,
    Action,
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
            SelectionChanged: { id: Schema.Option(Schema.String), index: Schema.Int },
            WindowChanged: { start: Schema.Int, end: Schema.Int, beforeCount: Schema.Int, afterCount: Schema.Int },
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
            init: ($) => {
                const ids = $.props.items.map(Struct.get('id'));
                const activeId = reconcile(ids, Option.fromUndefinedOr($.props.activeId), []);
                return State.make({
                    activeId,
                    previousIds: ids,
                    window: window({ count: ids.length, active: Number.max(0, indexOf(ids, activeId)), slots: $.props.layout.slots, mode: $.props.layout.mode }),
                    pointer: Pointer.cases.Idle.make({}),
                });
            },
            onPropsChange: (next, prev) => (next.activeId === prev.activeId && next.items.length === prev.items.length && next.items.every((e, i) => e.id === prev.items[i]?.id) && next.layout.slots === prev.layout.slots && next.layout.mode === prev.layout.mode ? undefined : Action.Synced({ activeId: next.activeId })),
            update: ($, message) => {
                const orientation = $.props.orientation ?? 'horizontal';
                const { state, activeIndex, selectionChanged, windowChanged } = reduce($.model, message, {
                    ids: $.props.items.map(Struct.get('id')),
                    slots: $.props.layout.slots,
                    mode: $.props.layout.mode,
                    rtl: orientation === 'horizontal' && Messages.direction($.reads) === 'rtl',
                    wrap: $.props.wrap,
                });
                const activated = Option.flatMap(Action.matchOrElse(message, { Activated: ({ id }) => Option.some(id), ActivatedCurrent: () => state.activeId }, Option.none<string>), (id) =>
                    Array.findFirstIndex($.props.items, (e) => e.id === id).pipe(Option.flatMap((index) => Option.map(Array.get($.props.items, index), (e) => Events.Activated({ id: e.id, value: e.value, index })))),
                );
                const emitted = [...(selectionChanged ? [Events.SelectionChanged({ id: state.activeId, index: activeIndex })] : []), ...(windowChanged ? [Events.WindowChanged(state.window)] : []), ...Option.toArray(activated)];
                const scroll = orientation === 'vertical' && selectionChanged ? Option.map(state.activeId, (id) => HtmlCommand.ScrollIntoView.make({ ref: ItemRef.at(id), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop)) : Option.none();
                return Option.match(scroll, {
                    onNone: () => (state === $.model && emitted.length === 0 ? $.model : $.set(state).emit(...emitted)),
                    onSome: (cmd) =>
                        $.set(state)
                            .emit(...emitted)
                            .run(cmd),
                });
            },
            parts: (p, model) => {
                const { items, label, layout, orientation = 'horizontal' } = p.props;
                const { beforeCount, afterCount } = model.window;
                const messages = Messages.builtin(p.reads.locale);
                const activeIndex = Number.max(0, Option.match(model.activeId, { onNone: () => -1, onSome: (cur) => items.findIndex((e) => e.id === cur) }));
                const placed = place(layout, { count: items.length, active: activeIndex, window: model.window, rtl: orientation === 'horizontal' && Messages.direction(p.reads) === 'rtl' });
                const visible = Array.filterMap(placed.items, (slot) => Result.fromOption(Array.get(items, slot.index), Function.constVoid).pipe(Result.map((e) => ({ ...slot, id: e.id, value: e.value, label: e.label }))));
                const overflow = ({ edge, count, direction, label: ariaLabel }: { readonly edge: 'start' | 'end'; readonly count: number; readonly direction: -1 | 1; readonly label: string }) =>
                    p.part('button', (b) =>
                        b
                            .attrs({
                                type: 'button',
                                'aria-label': ariaLabel,
                                'data-focus-strip-overflow': edge,
                                'data-count': `${count}`,
                                'aria-hidden': count === 0 ? 'true' : undefined,
                                tabindex: count === 0 ? '-1' : '0',
                                disabled: count === 0 ? '' : undefined,
                            })
                            .on('click', Action.Paged({ direction })),
                    );
                return {
                    items: visible,
                    window: model.window,
                    active: Array.findFirst(visible, Struct.get('active')),
                    heroX: placed.heroX,
                    totalWidth: placed.totalWidth,
                    root: p.part('div', (b) => {
                        const a = b
                            .attrs({
                                role: 'listbox',
                                tabindex: '0',
                                'aria-orientation': orientation,
                                'aria-label': label,
                                'aria-activedescendant': Option.match(model.activeId, { onNone: () => undefined, onSome: (id) => p.id('item', id) }),
                                'data-focus-strip': '',
                                'data-orientation': orientation,
                            })
                            .attrs({ 'data-overflow-start': beforeCount > 0 ? `${beforeCount}` : undefined, 'data-overflow-end': afterCount > 0 ? `${afterCount}` : undefined });
                        const s = a
                            .style(orientation === 'horizontal' ? { '--hero-width': `${layout.heroWidth}px`, '--hero-x': `${placed.heroX}px`, '--strip-width': `${placed.totalWidth}px`, '--active': `${activeIndex}` } : { '--active': `${activeIndex}` })
                            .on('keydown', KEY_HANDLERS[orientation], { preventDefault: true });
                        return Pointer.guards.Armed(model.pointer) ? s : s.on('pointermove', ({ x, y }) => Action.PointerMoved({ x, y }));
                    }),
                    item: p.part('div', (b, entry: (typeof visible)[number]) => {
                        const a = b.ref(ItemRef.at(entry.id)).attrs({ id: p.id('item', entry.id), role: 'option', 'aria-selected': `${entry.active}`, 'aria-label': entry.label, 'data-focus-strip-item': '', 'data-active': entry.active ? '' : undefined });
                        return a
                            .style(orientation === 'horizontal' ? { '--slot': `${entry.slot}`, '--item-x': `${entry.x}px`, '--item-scale': `${entry.scale}` } : { '--slot': `${entry.slot}` })
                            .on('pointerenter', () => Action.Selected({ id: entry.id, source: 'pointer' }))
                            .on('click', Action.Activated({ id: entry.id }));
                    }),
                    overflowStart: overflow({ edge: 'start', count: beforeCount, direction: -1, label: messages.previousItems }),
                    overflowEnd: overflow({ edge: 'end', count: afterCount, direction: 1, label: messages.nextItems }),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusStrip };
