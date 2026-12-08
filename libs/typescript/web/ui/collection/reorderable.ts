import { Array, Number, Option, pipe, Schema, Struct } from 'effect';
import { UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { SortableList, SortableListProps } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

const roles = {
    list: { list: 'list', row: 'listitem', cell: undefined, named: false },
    grid: { list: 'grid', row: 'row', cell: 'gridcell', named: true },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ selected: Schema.Array(Schema.String) });

const Message = UiSchema.TaggedEnum({ Toggled: { key: Schema.String, checked: Schema.Boolean }, Reordered: { from: Schema.Int, to: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const of = <A, I>({ item, key, label }: { readonly item: Schema.Codec<A, I>; readonly key: (item: A) => string; readonly label: (item: A) => string }) => {
    const Events = UiSchema.TaggedEnum({ Reordered: { items: Schema.Array(item) }, Toggled: { selected: Schema.Array(item) } });
    const chosen = (items: readonly A[], selected: ReadonlySet<string>) => items.filter((entry) => selected.has(key(entry)));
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
        init: () => ({ selected: [] }),
        update: {
            Toggled: ($, { key: toggled, checked }) => {
                const selected = $.props.items.map(key).filter((entry) => (entry === toggled ? checked : $.model.selected.includes(entry)));
                return $.set({ selected }).emit(Events.Toggled({ selected: chosen($.props.items, new Set(selected)) }));
            },
            Reordered: ($, { from, to }) =>
                Option.match(Array.get($.props.items, from), {
                    onNone: () => $.model,
                    onSome: (grabbed) => {
                        const moving = $.model.selected.includes(key(grabbed)) ? new Set($.model.selected) : new Set([key(grabbed)]);
                        const block = chosen($.props.items, moving);
                        const rest = $.props.items.filter((entry) => !moving.has(key(entry)));
                        const [before, after] = Array.splitAt(rest, Number.clamp(to - block.indexOf(grabbed), { minimum: 0, maximum: rest.length }));
                        return $.emit(Events.Reordered({ items: [...before, ...block, ...after] }));
                    },
                }),
        },
        parts: (p, model) => {
            const messages = Messages.builtin(p.reads.locale ?? undetermined);
            const role = roles[p.props.role];
            const selected = chosen(p.props.items, new Set(model.selected));
            return p.child(SortableList, {
                props: { items: p.props.items.map(key), disabled: p.props.disabled, orientation: p.props.orientation },
                onEmit: ({ from, to }) => Message.Reordered({ from, to }),
                parts: (sortable) => ({
                    dragging: sortable.dragging,
                    selected,
                    list: p.part(sortable.list, (builder) => builder.attrs({ role: role.list, 'aria-label': p.props.label })),
                    row: View.wrapPart(sortable.item, <B extends Parameters<typeof sortable.item>[0]['element'] & { readonly attrs: (attributes: Html.Attributes) => B }>({ element, item: entry }: { readonly element: B; readonly item: A }) =>
                        sortable.item({ element: element.attrs({ role: role.row, 'aria-label': role.named ? label(entry) : undefined }), id: key(entry) }),
                    ),
                    cell: p.part((builder) => builder.attrs({ role: role.cell })),
                    select: p.part('button', (builder, entry: A) => {
                        const checked = model.selected.includes(key(entry));
                        return builder
                            .attrs({ type: 'button', role: 'checkbox', 'aria-checked': `${checked}`, 'aria-label': messages.select({ label: label(entry) }), 'data-checked': checked ? '' : undefined, 'data-unchecked': checked ? undefined : '' })
                            .disabled(p.props.disabled === true)
                            .on('click', Message.Toggled({ key: key(entry), checked: !checked }));
                    }),
                    handle: View.wrapPart(sortable.handle, <B extends Parameters<typeof sortable.handle>[0]['element'] & { readonly attrs: (attributes: Html.Attributes) => B }>({ element, item: entry }: { readonly element: B; readonly item: A }) =>
                        sortable.handle({ element: element.attrs({ 'aria-label': messages.reorder({ label: label(entry) }) }), id: key(entry) }),
                    ),
                    actions: p.part((builder) => builder.attrs({ role: 'group', 'aria-label': messages.selected(selected.length) })),
                    status: p.part(sortable.status, (builder) =>
                        builder.attr('data-reorderable-status', '').children(
                            pipe(
                                Option.fromUndefinedOr(sortable.announcement),
                                Option.flatMap((announcement) =>
                                    Option.map(
                                        Array.findFirst(p.props.items, (entry) => key(entry) === announcement.id),
                                        (entry) => messages[announcement._tag]({ label: label(entry), position: announcement.position, count: announcement.count }),
                                    ),
                                ),
                                Option.getOrUndefined,
                            ),
                        ),
                    ),
                }),
            });
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reorderable = { of } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reorderable };
