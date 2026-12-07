import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Menu, MenuItem, MenuProps } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const ActionMenuMessage = UiSchema.TaggedEnum({ RequestedOpen: {}, RequestedClose: {}, PickedItem: { value: Schema.String } });
const ActionMenuEvents = UiSchema.TaggedEnum({ Picked: { value: Schema.String } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ActionMenu = Html.component({
    name: 'ActionMenu',
    props: Schema.Struct({ label: Schema.String, items: Schema.Array(MenuItem), ariaLabel: Schema.optional(Schema.String), disabled: Schema.optional(Schema.Boolean), side: MenuProps.fields.side, align: MenuProps.fields.align }),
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
        const disabled = props.disabled === true || props.items.every(({ disabled: itemDisabled }) => itemDisabled === true);
        return Menu(h, {
            props: { open: model.open, items: props.items, disabled, side: props.side, align: props.align },
            onEmit: {
                RequestedOpen: () => ActionMenuMessage.RequestedOpen(),
                RequestedClose: () => ActionMenuMessage.RequestedClose(),
                Picked: ({ value }) => ActionMenuMessage.PickedItem({ value }),
                Highlighted: () => undefined,
                RequestedQuery: () => undefined,
                Settled: () => undefined,
            },
            view: (menu) => {
                const trigger = menu.trigger({ element: h.button.attrs({ 'data-action-menu-trigger': '', 'aria-label': props.ariaLabel }) }).children(props.label);
                const items = props.items.map((item) => menu.item({ element: h.div.attr('data-action-menu-item', '').key(item.value), value: item.value }).children(item.label));
                const popup = menu.mounted ? menu.positioner(h.div.attr('data-action-menu-positioner', '')).children(menu.popup(h.div.attr('data-action-menu-popup', '')).children(items)) : undefined;
                return h.div.attr('data-action-menu', '').children(trigger, popup);
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionMenu };
