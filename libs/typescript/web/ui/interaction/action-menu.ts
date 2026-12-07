import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Menu, MenuItem, MenuProps } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const ActionMenuProps = Schema.Struct({
    label: Schema.String,
    items: Schema.Array(MenuItem),
    ariaLabel: Schema.optional(Schema.String),
    disabled: Schema.optional(Schema.Boolean),
    side: MenuProps.fields.side,
    align: MenuProps.fields.align,
    triggerClass: Schema.optional(Schema.String),
    positionerClass: Schema.optional(Schema.String),
    popupClass: Schema.optional(Schema.String),
    itemClass: Schema.optional(Schema.String),
});

const ActionMenuMessage = UiSchema.TaggedEnum({
    RequestedOpen: {},
    RequestedClose: {},
    PickedItem: { value: Schema.String },
});

const ActionMenuEvents = UiSchema.TaggedEnum({
    Picked: { value: Schema.String },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ActionMenu = Html.component({
    name: 'ActionMenu',
    props: ActionMenuProps,
    model: Schema.Struct({ open: Schema.Boolean }),
    message: ActionMenuMessage,
    events: ActionMenuEvents,
}).make({
    init: () => ({ open: false }),
    update: {
        RequestedOpen: ($) => ($.props.disabled === true ? $.model : $.evolve({ open: true })),
        RequestedClose: ($) => $.evolve({ open: false }),
        PickedItem: ($, { value }) => $.set({ open: false }).emit(ActionMenuEvents.Picked({ value })),
    },
    view: (h, model) => {
        const { props } = h;
        const disabled = props.disabled === true || props.items.every((item) => item.disabled === true);
        return Menu(h, {
            props: {
                open: model.open,
                items: props.items,
                disabled,
                side: props.side,
                align: props.align,
            },
            onEmit: {
                RequestedOpen: () => ActionMenuMessage.RequestedOpen(),
                RequestedClose: () => ActionMenuMessage.RequestedClose(),
                Picked: ({ value }) => ActionMenuMessage.PickedItem({ value }),
                Highlighted: () => undefined,
                RequestedQuery: () => undefined,
                Settled: () => undefined,
            },
            view: (menu) =>
                h.div(
                    menu.trigger({ element: h.button.class(props.triggerClass).attr('aria-label', props.ariaLabel) }).children(props.label),
                    menu.mounted ? menu.positioner(h.div.class(props.positionerClass)).children(menu.popup(h.div.class(props.popupClass)).children(props.items.map((item) => menu.item({ element: h.div.class(props.itemClass).key(item.value), value: item.value }).children(item.label)))) : undefined,
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionMenu, ActionMenuEvents, ActionMenuProps };
