import { Array, Equivalence, Number, Option, pipe, Schema, Struct } from 'effect';
import { UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { SortableList, SortableListProps } from 'effect/ui/kit';
import { decodePosition } from '#/collection/position';
import { SpatialNavigation } from '#/interaction/spatial-navigation';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const roles = {
    list: { list: 'list', row: 'listitem', cell: undefined, named: false, navigable: false },
    grid: { list: 'grid', row: 'row', cell: 'gridcell', named: true, navigable: true },
} as const;

const steps = { earlier: -1, later: 1 } as const;

const arrows = {
    vertical: { ltr: { earlier: 'moveUp', later: 'moveDown' }, rtl: { earlier: 'moveUp', later: 'moveDown' } },
    horizontal: { ltr: { earlier: 'moveLeft', later: 'moveRight' }, rtl: { earlier: 'moveRight', later: 'moveLeft' } },
} as const;

const sameOrder = Array.makeEquivalence(Equivalence.String);

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ selected: Schema.Array(Schema.String), moved: Schema.String.pipe(Schema.Array, Schema.Option), focused: Schema.Option(Schema.Struct({ key: Schema.String, column: Schema.Int })) });

const Message = UiSchema.TaggedEnum({ Toggled: { key: Schema.String, checked: Schema.Boolean }, Reordered: { from: Schema.Int, to: Schema.Int }, Moved: { at: Schema.Int }, Picked: {}, Navigated: { index: Schema.Int }, Reconciled: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reorderable = {
    of: <A, I>({ item, key, label }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string; readonly label: (item: A) => string }) => {
        const Events = UiSchema.TaggedEnum({ Reordered: { items: Schema.Array(item) }, Toggled: { selected: Schema.Array(item) } });
        const chosen = (items: readonly A[], selected: ReadonlySet<string>) => items.filter((entry) => selected.has(key(entry)));
        const place = (items: readonly A[], moving: ReadonlySet<string>, at: number) => {
            const rest = items.filter((entry) => !moving.has(key(entry)));
            const [before, after] = Array.splitAt(rest, Number.clamp(at, { minimum: 0, maximum: rest.length }));
            return [...before, ...chosen(items, moving), ...after];
        };
        return Html.component({
            name: 'Reorderable',
            props: Schema.Struct({
                items: Schema.Array(item),
                role: Schema.Literals(Struct.keys(roles)),
                label: Schema.String,
                disabled: SortableListProps.fields.disabled,
                orientation: SortableListProps.fields.orientation,
            }),
            model: Model,
            message: Message,
            events: Events,
            reads: { locale: { provider: Messages.Locale, optional: true } },
        }).make({
            init: () => ({ selected: [], moved: Option.none(), focused: Option.none() }),
            onPropsChange: (props, previous) => (sameOrder(props.items.map(key), previous.items.map(key)) ? undefined : Message.Reconciled()),
            update: {
                Reconciled: ($) => {
                    const keys = $.props.items.map(key);
                    const present = new Set(keys);
                    const held = new Set($.model.selected);
                    const selected = keys.filter((entry) => held.has(entry));
                    const focused = Option.filter($.model.focused, ({ key: current }) => present.has(current));
                    return sameOrder(selected, $.model.selected) && Option.isSome(focused) === Option.isSome($.model.focused) ? $.model : $.evolve({ selected, focused });
                },
                Toggled: ($, { key: toggled, checked }) => {
                    const held = new Set($.model.selected);
                    const selected = $.props.items.map(key).filter((entry) => (entry === toggled ? checked : held.has(entry)));
                    return $.evolve({ selected, moved: Option.none() }).emit(Events.Toggled({ selected: chosen($.props.items, new Set(selected)) }));
                },
                Reordered: ($, { from, to }) =>
                    Option.match(Array.get($.props.items, from), {
                        onNone: () => $.model,
                        onSome: (grabbed) => {
                            const held = new Set($.model.selected);
                            const moving = held.has(key(grabbed)) ? held : new Set([key(grabbed)]);
                            return $.evolve({ moved: Option.none() }).emit(Events.Reordered({ items: place($.props.items, moving, to - chosen($.props.items, moving).indexOf(grabbed)) }));
                        },
                    }),
                Moved: ($, { at }) => $.evolve({ moved: Option.some($.model.selected) }).emit(Events.Reordered({ items: place($.props.items, new Set($.model.selected), at) })),
                Picked: ($) => $.evolve({ moved: Option.none() }),
                Navigated: ($, { index }) => $.evolve({ focused: Option.map(Array.get($.props.items, index % $.props.items.length), (entry) => ({ key: key(entry), column: Math.floor(index / $.props.items.length) })) }),
            },
            parts: (p, model) => {
                const messages = Messages.builtin(p.reads.locale);
                const { items, orientation = 'vertical' } = p.props;
                const itemKeys = items.map(key);
                const role = roles[p.props.role];
                const marked = new Set(model.selected);
                const selected = chosen(items, marked);
                const start = Array.findFirstIndex(items, (entry) => marked.has(key(entry)));
                const unavailable = p.props.disabled === true || Option.isNone(start);
                const positions = unavailable ? [] : Array.range(0, items.length - selected.length);
                const order = new Map(Array.map(itemKeys, (id, at) => [id, at] as const));
                const cellAt = (held: string, column: number) => Option.fromUndefinedOr(order.get(held)).pipe(Option.map((at) => column * items.length + at));
                const stop = (entry: A, column: number) => cellAt(key(entry), column).pipe(Option.filter(() => role.navigable));
                const focused = model.focused.pipe(
                    Option.flatMap(({ key: held, column }) => cellAt(held, column)),
                    Option.getOrElse(() => 0),
                );
                return p.child(SortableList, {
                    props: { items: itemKeys, disabled: p.props.disabled, orientation },
                    onEmit: ({ from, to }) => Message.Reordered({ from, to }),
                    parts: (sortable) =>
                        p.child(SpatialNavigation, {
                            props: { focused },
                            onEmit: { Moved: ({ index }) => Message.Navigated({ index }), Activated: () => undefined },
                            parts: (navigation) => {
                                const picked = p.part('button', (builder) => builder.on('click', Message.Picked()));
                                const listed = p.part(sortable.list, (builder) => builder.attrs({ role: role.list, 'aria-label': p.props.label }));
                                const celled = p.part('div', (builder) => builder.attrs({ role: role.cell }));
                                return {
                                    dragging: sortable.dragging,
                                    selected,
                                    positions,
                                    list: View.wrapPart(listed, <B extends View.PartTarget<string>>(element: B) => listed(role.navigable ? navigation.grid(element) : element)),
                                    row: View.wrapPart(sortable.item, <B extends Parameters<typeof sortable.item>[0]['element'] & { readonly attrs: (attributes: Html.Attributes) => B }>({ element, item: entry }: { readonly element: B; readonly item: A }) =>
                                        sortable.item({ element: element.attrs({ role: role.row, 'aria-label': role.named ? label(entry) : undefined }), id: key(entry) }),
                                    ),
                                    cell: View.wrapPart(celled, <B extends View.PartTarget<'div'>>(element: B, entry: A, column: number) =>
                                        celled(
                                            stop(entry, column).pipe(
                                                Option.match({
                                                    onNone: () => element,
                                                    onSome: (at) => navigation.item(element, at),
                                                }),
                                            ),
                                        ),
                                    ),
                                    widget: View.wrapPart(navigation.widget, <B extends View.PartTarget<string>>(element: B, entry: A, column: number) =>
                                        stop(entry, column).pipe(
                                            Option.match({
                                                onNone: () => element,
                                                onSome: (at) => navigation.widget(element, at),
                                            }),
                                        ),
                                    ),
                                    select: p.part('button', (builder, entry: A) => {
                                        const checked = marked.has(key(entry));
                                        return builder
                                            .attrs({ type: 'button', role: 'checkbox', 'aria-checked': `${checked}`, 'aria-label': messages.select({ label: label(entry) }), 'data-checked': checked ? '' : undefined, 'data-unchecked': checked ? undefined : '' })
                                            .disabled(p.props.disabled === true)
                                            .on('click', Message.Toggled({ key: key(entry), checked: !checked }));
                                    }),
                                    handle: View.wrapPart(sortable.handle, <B extends Parameters<typeof sortable.handle>[0]['element'] & { readonly attrs: (attributes: Html.Attributes) => B }>({ element, item: entry }: { readonly element: B; readonly item: A }) =>
                                        sortable.handle({ element: picked(element.attrs({ 'aria-label': messages.reorder({ label: label(entry) }) })), id: key(entry) }),
                                    ),
                                    actions: p.part((builder) => builder.attrs({ role: 'group', 'aria-label': messages.selected(selected.length) })),
                                    move: p.part('button', (builder, toward: keyof typeof steps) => {
                                        const target = start.pipe(
                                            Option.map((at) => at + steps[toward]),
                                            Option.filter((at) => p.props.disabled !== true && !sameOrder(place(items, marked, at).map(key), itemKeys)),
                                        );
                                        return builder.attrs({ type: 'button', 'aria-label': messages[arrows[orientation][p.reads.locale?.getTextInfo().direction ?? 'ltr'][toward]], 'aria-disabled': Option.isNone(target) ? 'true' : undefined, 'data-disabled': Option.isNone(target) ? '' : undefined }).on('click', () =>
                                            target.pipe(
                                                Option.map((at) => Message.Moved({ at })),
                                                Option.getOrUndefined,
                                            ),
                                        );
                                    }),
                                    moveTo: p.part('select', (builder) =>
                                        builder
                                            .attr('aria-label', messages.moveTo)
                                            .disabled(unavailable)
                                            .value(Option.match(start, { onNone: () => '', onSome: (at) => `${at}` }))
                                            .on('change', ({ value }) =>
                                                pipe(
                                                    decodePosition(value),
                                                    Option.map((at) => Message.Moved({ at })),
                                                    Option.getOrUndefined,
                                                ),
                                            ),
                                    ),
                                    position: p.part('option', (builder, at: number) => builder.attr('value', `${at}`).children(messages.position({ position: at + 1, count: items.length }))),
                                    status: p.part(sortable.status, (builder) =>
                                        builder.attrs({ 'data-reorderable-status': '', 'data-visually-hidden': '' }).children(
                                            pipe(
                                                Option.filter(model.moved, () => sortable.moving === undefined),
                                                Option.flatMap((keys) => {
                                                    const moved = new Set(keys);
                                                    return Option.map(
                                                        Array.findFirstIndex(items, (entry) => moved.has(key(entry))),
                                                        (at) => messages.Moved({ label: chosen(items, moved).map(label), position: at + 1, count: items.length }),
                                                    );
                                                }),
                                                Option.orElse(() =>
                                                    Option.flatMap(Option.fromUndefinedOr(sortable.announcement), (announcement) =>
                                                        Option.map(
                                                            Array.findFirst(items, (entry) => key(entry) === announcement.id),
                                                            (entry) => messages[announcement._tag]({ label: label(entry), position: announcement.position, count: announcement.count }),
                                                        ),
                                                    ),
                                                ),
                                                Option.getOrUndefined,
                                            ),
                                        ),
                                    ),
                                };
                            },
                        }),
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable };
