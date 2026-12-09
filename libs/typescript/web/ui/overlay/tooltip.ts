import { Option, Schema, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Tooltip as KitTooltip, TooltipProps } from 'effect/ui/kit';
import { CssLength } from '#/overlay/css-length';

// --- [MODELS] --------------------------------------------------------------------------

const Placement = Struct.omit(TooltipProps.fields, ['sideOffset', 'alignOffset', 'collisionPadding', 'arrowPadding', 'delay', 'closeDelay']);

const events = { Pressed: {}, RequestedOpen: {}, RequestedClose: {} };

const Events = UiSchema.TaggedEnum(events);

const Message = UiSchema.TaggedEnum({ ...events, Measured: { sideOffset: Schema.Option(Schema.Finite) } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tooltip = Html.component({
    name: 'OverlayTooltip',
    props: Schema.Struct(Placement),
    model: Schema.Option(Schema.Finite),
    message: Message,
    events: Events,
    slots: ['trigger', 'body'],
}).make({
    init: () => Option.none(),
    update: {
        Measured: (_, { sideOffset }) => sideOffset,
        Pressed: ($) => $.emit(Events.Pressed()),
        RequestedOpen: ($) => $.emit(Events.RequestedOpen()),
        RequestedClose: ($) => $.emit(Events.RequestedClose()),
    },
    view: (h, sideOffset) =>
        KitTooltip(h, {
            props: { ...h.props, sideOffset: Option.getOrUndefined(sideOffset) },
            onEmit: { RequestedOpen: () => Message.RequestedOpen(), RequestedClose: () => Message.RequestedClose() },
            view: (tooltip) =>
                h.span
                    .attr('data-overlay-anchor', '')
                    .onMount(CssLength.sideOffset().pipe(Mount.map((measured) => Message.Measured({ sideOffset: measured }))))
                    .children(Button(h, { element: tooltip.trigger(h.button.attr('data-overlay-trigger', '')), onPress: Message.Pressed() }).children(h.slots.trigger), tooltip.positioner(h.div).children(tooltip.popup(h.div.attr('data-overlay-tooltip', '')).children(h.slots.body))),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tooltip };
