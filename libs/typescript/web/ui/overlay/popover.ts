import { Option, Schema, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Popover as KitPopover, PopoverDismissReason, PopoverOpenReason, PopoverProps } from 'effect/ui/kit';
import { CssLength } from '#/overlay/css-length';

// --- [MODELS] --------------------------------------------------------------------------

const Placement = Struct.omit(PopoverProps.fields, ['sideOffset', 'alignOffset', 'collisionPadding', 'arrowPadding']);

const events = { RequestedOpen: { reason: PopoverOpenReason }, RequestedClose: { reason: PopoverDismissReason }, Settled: { open: Schema.Boolean } };

const Events = UiSchema.TaggedEnum(events);

const Message = UiSchema.TaggedEnum({ ...events, Measured: { sideOffset: Schema.Option(Schema.Finite) } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Popover = Html.component({
    name: 'OverlayPopover',
    props: Schema.Struct({ ...Placement, title: Schema.String, description: Schema.optionalKey(Schema.String) }),
    model: Schema.Option(Schema.Finite),
    message: Message,
    events: Events,
    slots: ['trigger', 'body'],
}).make({
    init: () => Option.none(),
    update: {
        Measured: (_, { sideOffset }) => sideOffset,
        RequestedOpen: ($, { reason }) => $.emit(Events.RequestedOpen({ reason })),
        RequestedClose: ($, { reason }) => $.emit(Events.RequestedClose({ reason })),
        Settled: ($, { open }) => $.emit(Events.Settled({ open })),
    },
    view: (h, sideOffset) => {
        const { title, description } = h.props;
        return KitPopover(h, {
            props: { ...Struct.pick(h.props, Struct.keys(Placement)), sideOffset: Option.getOrUndefined(sideOffset) },
            onEmit: {
                RequestedOpen: ({ reason }) => Message.RequestedOpen({ reason }),
                RequestedClose: ({ reason }) => Message.RequestedClose({ reason }),
                Settled: ({ open }) => Message.Settled({ open }),
            },
            view: (popover) =>
                h.div
                    .attr('data-overlay-anchor', '')
                    .onMount(CssLength.sideOffset().pipe(Mount.map((measured) => Message.Measured({ sideOffset: measured }))))
                    .children(
                        popover.trigger({ element: h.button.attr('data-overlay-trigger', '') }).children(h.slots.trigger),
                        popover
                            .portal(h.div)
                            ?.children(
                                popover
                                    .positioner(h.div)
                                    .children(popover.popup(h.div.attr('data-overlay-popup', '')).children(popover.title(h.h2.attr('data-overlay-title', '')).children(title), description === undefined ? undefined : popover.description(h.p.attr('data-overlay-description', '')).children(description), h.slots.body)),
                            ),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Popover };
