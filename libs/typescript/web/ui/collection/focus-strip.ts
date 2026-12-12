import { Array, Number, Option, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { Messages } from '#/messages';

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(['spatial-anchor', 'center-locked']);

class Layout extends Schema.Opaque<Layout>()(
    Schema.Struct({
        heroWidth: Schema.Finite.check(Schema.isGreaterThan(0)),
        neighborScale: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMinimum: true })),
        heroGap: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
        outerGap: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
        mode: Mode,
        slots: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)),
    }),
) {}

class WindowRange extends Schema.Opaque<WindowRange>()(
    Schema.Struct({
        start: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
        end: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
        beforeCount: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
        afterCount: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
    }),
) {}

class PointerState extends Schema.Opaque<PointerState>()(
    Schema.Struct({
        armed: Schema.Boolean,
        last: Schema.Option(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })),
    }),
) {}

const StripModel = Schema.Struct({
    activeId: Schema.Option(Schema.String),
    previousIds: Schema.Array(Schema.String),
    window: WindowRange,
    pointer: PointerState,
});

const StripMessage = UiSchema.TaggedEnum({
    Stepped: { delta: Schema.Int },
    Paged: { direction: Schema.Literals([-1, 1]) },
    Jumped: { ordinal: Schema.Int },
    Selected: { id: Schema.String, source: Schema.Literals(['keyboard', 'pointer']) },
    PointerMoved: { x: Schema.Finite, y: Schema.Finite },
    Activated: { id: Schema.String },
    Synced: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isJumpOrdinal = Number.between({ minimum: 1, maximum: 9 });

const indexOf = (ids: readonly string[], id: Option.Option<string>) => Option.match(id, { onNone: () => -1, onSome: (current) => ids.indexOf(current) });

const makeRange = (safeCount: number, safeSlots: number, start: number): WindowRange => {
    const end = Math.min(safeCount, start + safeSlots);
    return WindowRange.make({ start, end, beforeCount: start, afterCount: safeCount - end });
};

const window = ({ count, active, slots, mode = 'spatial-anchor', previous }: { readonly count: number; readonly active: number; readonly slots: number; readonly mode?: typeof Mode.Type | undefined; readonly previous?: WindowRange | undefined }): WindowRange => {
    const safeCount = Math.max(0, count);
    const safeSlots = Math.max(1, slots);
    if (safeCount <= safeSlots) {
        return makeRange(safeCount, safeSlots, 0);
    }
    const clampedActive = Number.clamp(active, { minimum: 0, maximum: safeCount - 1 });
    const maxStart = Math.max(0, safeCount - safeSlots);
    if (mode === 'center-locked' || previous === undefined || previous.end - previous.start !== safeSlots) {
        return makeRange(safeCount, safeSlots, Number.clamp(clampedActive - Math.floor(safeSlots / 2), { minimum: 0, maximum: maxStart }));
    }
    if (clampedActive < previous.start) {
        return makeRange(safeCount, safeSlots, clampedActive);
    }
    if (clampedActive >= previous.end) {
        return makeRange(safeCount, safeSlots, clampedActive - safeSlots + 1);
    }
    return makeRange(safeCount, safeSlots, Number.clamp(previous.start, { minimum: 0, maximum: maxStart }));
};

const place = (
    spec: Layout,
    {
        count,
        active,
        window: rangeOverride,
        rtl = false,
    }: {
        readonly count: number;
        readonly active: number;
        readonly window?: WindowRange | undefined;
        readonly rtl?: boolean | undefined;
    },
) => {
    const range = rangeOverride ?? window({ count, active, slots: spec.slots, mode: spec.mode });
    const indices = Array.makeBy(Math.max(0, range.end - range.start), (slot) => range.start + slot);
    const neighborWidth = spec.heroWidth * spec.neighborScale;
    const [totalWidth, centers] = Array.mapAccum(indices, 0, (cursor, index, slot) => {
        const previousIndex = indices[slot - 1];
        const gap = previousIndex === active || index === active ? spec.heroGap : spec.outerGap;
        const startX = previousIndex === undefined ? 0 : cursor + gap;
        const width = index === active ? spec.heroWidth : neighborWidth;
        return [startX + width, startX + width / 2] as const;
    });
    const activeSlot = indices.indexOf(active);
    const anchorOffset = spec.mode === 'center-locked' && activeSlot !== -1 ? (centers[activeSlot] ?? totalWidth / 2) : totalWidth / 2;
    const sign = rtl ? -1 : 1;
    const items = Array.zipWith(indices, centers, (index, center) => ({
        index,
        slot: index - range.start,
        x: Number.round((center - anchorOffset) * sign, 3) + 0,
        scale: index === active ? 1 : spec.neighborScale,
        active: index === active,
    }));
    return { totalWidth: Number.round(totalWidth, 3) + 0, heroX: activeSlot === -1 ? 0 : (items[activeSlot]?.x ?? 0), items };
};

const reconcile = (ids: readonly string[], activeId: Option.Option<string>, previousIds: readonly string[]): Option.Option<string> =>
    Array.match(ids, {
        onEmpty: () => Option.none(),
        onNonEmpty: (present) =>
            Option.match(activeId, {
                onNone: () => Option.some(Array.headNonEmpty(present)),
                onSome: (current) =>
                    present.includes(current)
                        ? Option.some(current)
                        : Array.findFirstIndex(previousIds, (id) => id === current).pipe(
                              Option.flatMap((oldIndex) => Array.get(present, Math.min(oldIndex, present.length - 1))),
                              Option.orElse(() => Option.some(Array.headNonEmpty(present))),
                          ),
            }),
    });

const step = (ids: readonly string[], { activeId, delta, rtl = false, wrap = false }: { readonly activeId: Option.Option<string>; readonly delta: number; readonly rtl?: boolean | undefined; readonly wrap?: boolean | undefined }): Option.Option<string> =>
    Array.match(ids, {
        onEmpty: () => Option.none(),
        onNonEmpty: (present) => {
            const current = Option.match(activeId, { onNone: () => 0, onSome: (id) => Math.max(0, present.indexOf(id)) });
            const raw = current + (rtl ? -delta : delta);
            const next = wrap ? ((raw % present.length) + present.length) % present.length : Number.clamp(raw, { minimum: 0, maximum: present.length - 1 });
            return Array.get(present, next);
        },
    });

const lockPointer = (state: PointerState): PointerState => PointerState.make({ armed: false, last: state.last });

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusStrip = {
    Layout,
    place,
    window,
    reconcile,
    step,
    of: <A, I>(itemCodec: Schema.Codec<A, I>) => {
        const Entry = Schema.Struct({ id: Schema.String, value: itemCodec, label: Schema.String });
        const Events = UiSchema.TaggedEnum({
            Activated: { id: Schema.String, value: itemCodec, index: Schema.Int },
            SelectionChanged: { id: Schema.Option(Schema.String), index: Schema.Int },
            WindowChanged: { start: Schema.Int, end: Schema.Int, beforeCount: Schema.Int, afterCount: Schema.Int },
        });
        return Html.component({
            name: 'FocusStrip',
            props: Schema.Struct({
                items: Schema.Array(Entry),
                activeId: Schema.optional(Schema.String),
                label: Schema.String,
                layout: Layout,
                wrap: Schema.optional(Schema.Boolean),
            }),
            model: StripModel,
            message: StripMessage,
            events: Events,
            reads: { locale: { provider: Messages.Locale, optional: true } },
        }).make({
            init: ($) => {
                const ids = $.props.items.map(Struct.get('id'));
                const activeId = reconcile(ids, Option.fromUndefinedOr($.props.activeId), []);
                return { activeId, previousIds: ids, window: window({ count: ids.length, active: Math.max(0, indexOf(ids, activeId)), slots: $.props.layout.slots, mode: $.props.layout.mode }), pointer: PointerState.make({ armed: false, last: Option.none() }) };
            },
            onPropsChange: (props, previous) => {
                const sameActive = props.activeId === previous.activeId;
                const sameIds = props.items.length === previous.items.length && props.items.every((entry, idx) => entry.id === previous.items[idx]?.id);
                const sameSlots = props.layout.slots === previous.layout.slots && props.layout.mode === previous.layout.mode;
                return sameActive && sameIds && sameSlots ? undefined : StripMessage.Synced();
            },
            update: ($, message) => {
                const ids = $.props.items.map(Struct.get('id'));
                const rtl = $.reads.locale?.getTextInfo().direction === 'rtl';
                const apply = (nextActive: Option.Option<string>, nextPointer: PointerState, previousIds = ids) => {
                    const activeIndex = indexOf(ids, nextActive);
                    const nextWindow = window({ count: ids.length, active: Math.max(0, activeIndex), slots: $.props.layout.slots, mode: $.props.layout.mode, previous: $.model.window });
                    const selectionChanged = Option.getOrUndefined(nextActive) !== Option.getOrUndefined($.model.activeId);
                    const windowChanged = nextWindow.start !== $.model.window.start || nextWindow.end !== $.model.window.end || nextWindow.beforeCount !== $.model.window.beforeCount || nextWindow.afterCount !== $.model.window.afterCount;
                    return $.evolve({ activeId: nextActive, previousIds, window: nextWindow, pointer: nextPointer }).emit(...(selectionChanged ? [Events.SelectionChanged({ id: nextActive, index: activeIndex })] : []), ...(windowChanged ? [Events.WindowChanged(nextWindow)] : []));
                };
                return StripMessage.match(message, {
                    Synced: () => apply(reconcile(ids, $.props.activeId === undefined ? $.model.activeId : Option.some($.props.activeId), $.model.previousIds), $.model.pointer, ids),
                    Stepped: ({ delta }) => apply(step(ids, { activeId: $.model.activeId, delta, rtl, wrap: $.props.wrap }), lockPointer($.model.pointer)),
                    Paged: ({ direction }) => apply(step(ids, { activeId: $.model.activeId, delta: direction * Math.max(1, $.props.layout.slots), wrap: false }), lockPointer($.model.pointer)),
                    Jumped: ({ ordinal }) => Option.match(isJumpOrdinal(ordinal) ? Array.get(ids, ordinal - 1) : Option.none(), { onNone: () => $.model, onSome: (id) => apply(Option.some(id), lockPointer($.model.pointer)) }),
                    Selected: ({ id, source }) => ((source === 'keyboard' || $.model.pointer.armed) && ids.includes(id) ? apply(Option.some(id), source === 'keyboard' ? lockPointer($.model.pointer) : $.model.pointer) : $.model),
                    PointerMoved: ({ x, y }) =>
                        $.evolve({
                            pointer: Option.match($.model.pointer.last, {
                                onNone: () => PointerState.make({ armed: false, last: Option.some({ x, y }) }),
                                onSome: (previous) => (previous.x === x && previous.y === y ? $.model.pointer : PointerState.make({ armed: true, last: Option.some({ x, y }) })),
                            }),
                        }),
                    Activated: ({ id }) =>
                        Array.findFirstIndex($.props.items, (entry) => entry.id === id).pipe(
                            Option.flatMap((index) => Option.map(Array.get($.props.items, index), (entry) => ({ entry, index }))),
                            Option.match({
                                onNone: () => $.model,
                                onSome: ({ entry, index }) => apply(Option.some(entry.id), $.model.pointer).emit(Events.Activated({ id: entry.id, value: entry.value, index })),
                            }),
                        ),
                });
            },
            parts: (p, model) => {
                const { items, label, layout } = p.props;
                const messages = Messages.builtin(p.reads.locale);
                const rtl = p.reads.locale?.getTextInfo().direction === 'rtl';
                const ids = items.map(Struct.get('id'));
                const activeIndex = Math.max(0, indexOf(ids, model.activeId));
                const placed = place(layout, { count: items.length, active: activeIndex, window: model.window, rtl });
                const visible = Array.getSomes(placed.items.map((slot) => Option.map(Array.get(items, slot.index), (entry) => ({ ...slot, id: entry.id, value: entry.value, label: entry.label }))));
                const activeId = Option.getOrUndefined(model.activeId);
                const firstId = Option.getOrUndefined(Array.head(ids));
                const lastId = Option.getOrUndefined(Array.last(ids));
                const keys = HtmlKeyboard.shortcuts([
                    { key: 'ArrowLeft', repeat: true, message: StripMessage.Stepped({ delta: -1 }) },
                    { key: 'ArrowRight', repeat: true, message: StripMessage.Stepped({ delta: 1 }) },
                    { key: 'PageUp', message: StripMessage.Paged({ direction: -1 }) },
                    { key: 'PageDown', message: StripMessage.Paged({ direction: 1 }) },
                    ...(firstId === undefined ? [] : [{ key: 'Home', message: StripMessage.Selected({ id: firstId, source: 'keyboard' }) }]),
                    ...(lastId === undefined ? [] : [{ key: 'End', message: StripMessage.Selected({ id: lastId, source: 'keyboard' }) }]),
                    ...(activeId === undefined
                        ? []
                        : [
                              { key: 'Enter', message: StripMessage.Activated({ id: activeId }) },
                              { key: ' ', message: StripMessage.Activated({ id: activeId }) },
                          ]),
                    ...Array.range(1, 9).map((ordinal) => ({ key: `${ordinal}`, mod: true, message: StripMessage.Jumped({ ordinal }) })),
                ]);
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
                            })
                            .disabled(count === 0)
                            .on('click', StripMessage.Paged({ direction })),
                    );
                return {
                    items: visible,
                    window: model.window,
                    active: Array.findFirst(visible, Struct.get('active')),
                    heroX: placed.heroX,
                    totalWidth: placed.totalWidth,
                    root: p.part('div', (b) =>
                        b
                            .attrs({
                                role: 'listbox',
                                tabindex: '0',
                                'aria-orientation': 'horizontal',
                                'aria-label': label,
                                'aria-activedescendant': activeId === undefined ? undefined : p.id('item', activeId),
                                'data-focus-strip': '',
                                'data-overflow-start': model.window.beforeCount > 0 ? `${model.window.beforeCount}` : undefined,
                                'data-overflow-end': model.window.afterCount > 0 ? `${model.window.afterCount}` : undefined,
                            })
                            .style({
                                '--hero-width': `${layout.heroWidth}px`,
                                '--hero-x': `${placed.heroX}px`,
                                '--strip-width': `${placed.totalWidth}px`,
                                '--active': `${activeIndex}`,
                            })
                            .on('keydown', keys, { preventDefault: true })
                            .on('pointermove', ({ x, y }) => StripMessage.PointerMoved({ x, y })),
                    ),
                    item: p.part('div', (b, entry: (typeof visible)[number]) =>
                        b
                            .attrs({
                                id: p.id('item', entry.id),
                                role: 'option',
                                'aria-selected': `${entry.active}`,
                                'aria-label': entry.label,
                                'data-focus-strip-item': '',
                                'data-active': entry.active ? '' : undefined,
                            })
                            .style({ '--slot': `${entry.slot}`, '--item-x': `${entry.x}px`, '--item-scale': `${entry.scale}` })
                            .on('pointerenter', () => StripMessage.Selected({ id: entry.id, source: 'pointer' }))
                            .on('click', StripMessage.Activated({ id: entry.id })),
                    ),
                    overflowStart: overflow({ edge: 'start', count: model.window.beforeCount, direction: -1, label: messages.previousItems }),
                    overflowEnd: overflow({ edge: 'end', count: model.window.afterCount, direction: 1, label: messages.nextItems }),
                };
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusStrip };
