import { Array, Equivalence, Number, Option, pipe, Schema, Struct } from 'effect';
import { UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { SortableList, SortableListProps } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Position = Schema.NumberFromString.check(Schema.isInt());

const roles = {
    list: { list: 'list', row: 'listitem', cell: undefined, named: false },
    grid: { list: 'grid', row: 'row', cell: 'gridcell', named: true },
} as const;

const steps = { earlier: -1, later: 1 } as const;

const arrows = {
    vertical: { ltr: { earlier: 'moveUp', later: 'moveDown' }, rtl: { earlier: 'moveUp', later: 'moveDown' } },
    horizontal: { ltr: { earlier: 'moveLeft', later: 'moveRight' }, rtl: { earlier: 'moveRight', later: 'moveLeft' } },
} as const;

const sameOrder = Array.makeEquivalence(Equivalence.String);

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ selected: Schema.Array(Schema.String), moved: Schema.String.pipe(Schema.Array, Schema.Option) });

const Message = UiSchema.TaggedEnum({ Toggled: { key: Schema.String, checked: Schema.Boolean }, Reordered: { from: Schema.Int, to: Schema.Int }, Moved: { at: Schema.Int }, Picked: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const of = <A, I>({ item, key, label }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string; readonly label: (item: A) => string }) => {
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
        init: () => ({ selected: [], moved: Option.none() }),
        update: {
            Toggled: ($, { key: toggled, checked }) => {
                const selected = $.props.items.map(key).filter((entry) => (entry === toggled ? checked : $.model.selected.includes(entry)));
                return $.set({ selected, moved: Option.none() }).emit(Events.Toggled({ selected: chosen($.props.items, new Set(selected)) }));
            },
            Reordered: ($, { from, to }) =>
                Option.match(Array.get($.props.items, from), {
                    onNone: () => $.model,
                    onSome: (grabbed) => {
                        const moving = $.model.selected.includes(key(grabbed)) ? new Set($.model.selected) : new Set([key(grabbed)]);
                        return $.evolve({ moved: Option.none() }).emit(Events.Reordered({ items: place($.props.items, moving, to - chosen($.props.items, moving).indexOf(grabbed)) }));
                    },
                }),
            Moved: ($, { at }) => $.evolve({ moved: Option.some($.model.selected) }).emit(Events.Reordered({ items: place($.props.items, new Set($.model.selected), at) })),
            Picked: ($) => $.evolve({ moved: Option.none() }),
        },
        parts: (p, model) => {
            const messages = Messages.builtin(p.reads.locale);
            const { items, orientation = 'vertical' } = p.props;
            const role = roles[p.props.role];
            const marked = new Set(model.selected);
            const selected = chosen(items, marked);
            const start = Array.findFirstIndex(items, (entry) => marked.has(key(entry)));
            const unavailable = p.props.disabled === true || Option.isNone(start);
            const positions = unavailable ? [] : Array.range(0, items.length - selected.length);
            return p.child(SortableList, {
                props: { items: items.map(key), disabled: p.props.disabled, orientation },
                onEmit: ({ from, to }) => Message.Reordered({ from, to }),
                parts: (sortable) => {
                    const picked = p.part('button', (builder) => builder.on('click', Message.Picked()));
                    return {
                        dragging: sortable.dragging,
                        selected,
                        positions,
                        list: p.part(sortable.list, (builder) => builder.attrs({ role: role.list, 'aria-label': p.props.label })),
                        row: View.wrapPart(sortable.item, <B extends Parameters<typeof sortable.item>[0]['element'] & { readonly attrs: (attributes: Html.Attributes) => B }>({ element, item: entry }: { readonly element: B; readonly item: A }) =>
                            sortable.item({ element: element.attrs({ role: role.row, 'aria-label': role.named ? label(entry) : undefined }), id: key(entry) }),
                        ),
                        cell: p.part((builder) => builder.attrs({ role: role.cell })),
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
                                Option.filter((at) => p.props.disabled !== true && !sameOrder(place(items, marked, at).map(key), items.map(key))),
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
                                        Schema.decodeOption(Position)(value),
                                        Option.map((at) => Message.Moved({ at })),
                                        Option.getOrUndefined,
                                    ),
                                ),
                        ),
                        position: p.part('option', (builder, at: number) => builder.attr('value', `${at}`).children(messages.position({ position: at + 1, count: items.length }))),
                        status: p.part(sortable.status, (builder) =>
                            builder.attr('data-reorderable-status', '').children(
                                pipe(
                                    Option.filter(model.moved, () => sortable.moving === undefined),
                                    Option.flatMap((keys) =>
                                        Option.map(
                                            Array.findFirstIndex(items, (entry) => keys.includes(key(entry))),
                                            (at) => messages.Moved({ label: chosen(items, new Set(keys)).map(label), position: at + 1, count: items.length }),
                                        ),
                                    ),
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
            });
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reorderable = { of } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable };
