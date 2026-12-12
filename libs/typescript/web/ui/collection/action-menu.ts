import { Array, Option, pipe, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Menu, MenuProps } from 'effect/ui/kit';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Position = Schema.NumberFromString.check(Schema.isInt());

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ open: Schema.Boolean });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ActionMenu = {
    of: <A, I>(item: Schema.Codec<A, I>) => {
        const Message = UiSchema.TaggedEnum({ RequestedOpen: {}, RequestedClose: {}, PickedItem: { value: item } });
        const Events = UiSchema.TaggedEnum({ Picked: { value: item } });
        return Html.component({
            name: 'ActionMenu',
            props: Schema.Struct({
                label: Schema.String,
                items: Schema.NonEmptyArray(Schema.Struct({ value: item, label: Schema.String, disabled: Schema.optional(Schema.Boolean) })),
                ariaLabel: Schema.optional(Schema.String),
                disabled: Schema.optional(Schema.Boolean),
                side: MenuProps.fields.side,
                align: MenuProps.fields.align,
            }),
            model: Model,
            message: Message,
            events: Events,
        }).make({
            init: () => ({ open: false }),
            update: {
                RequestedOpen: ($) => $.evolve({ open: $.props.disabled !== true }),
                RequestedClose: ($) => $.evolve({ open: false }),
                PickedItem: ($, { value }) => $.set({ open: false }).emit(Events.Picked({ value })),
            },
            view: (h, model) => {
                const { props } = h;
                const entries = props.items.map(({ label, disabled }, position) => ({ value: `${position}`, label, disabled }));
                return Menu(h, {
                    props: { open: model.open, items: entries, disabled: props.disabled === true || props.items.every(({ disabled }) => disabled === true), side: props.side, align: props.align },
                    onEmit: {
                        RequestedOpen: () => Message.RequestedOpen(),
                        RequestedClose: () => Message.RequestedClose(),
                        Picked: ({ value }) =>
                            pipe(
                                Schema.decodeOption(Position)(value),
                                Option.flatMap((position) => Array.get(props.items, position)),
                                Option.map((picked) => Message.PickedItem({ value: picked.value })),
                                Option.getOrUndefined,
                            ),
                        Highlighted: () => undefined,
                        RequestedQuery: () => undefined,
                        Settled: () => undefined,
                    },
                    view: (menu) =>
                        h.div.children(
                            menu.trigger({ element: h.button.attr('aria-label', props.ariaLabel) }).children(props.label),
                            menu.mounted ? menu.positioner(h.div).children(menu.popup(h.div).children(entries.map((entry) => menu.item({ element: h.div.key(entry.value), value: entry.value }).children(entry.label)))) : undefined,
                        ),
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionMenu };
