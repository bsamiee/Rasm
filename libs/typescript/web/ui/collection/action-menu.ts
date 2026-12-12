import { Array, Option, pipe, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Menu, MenuProps } from 'effect/ui/kit';
import { decodePosition } from '#/collection/position';

// --- [MODELS] --------------------------------------------------------------------------

const Model = Schema.Struct({ open: Schema.Boolean });

const Tone = Schema.Literals(['neutral', 'danger']);
// --- [COMPOSITION] ---------------------------------------------------------------------

const ActionMenu = {
    of: <A, I>(item: Schema.Codec<A, I>) => {
        const Message = UiSchema.TaggedEnum({ RequestedOpen: {}, RequestedClose: {}, PickedItem: { value: item } });
        const Events = UiSchema.TaggedEnum({ Picked: { value: item } });
        return Html.component({
            name: 'ActionMenu',
            props: Schema.Struct({
                label: Schema.optional(Schema.String),
                items: Schema.NonEmptyArray(
                    Schema.Struct({
                        value: item,
                        label: Schema.String,
                        disabled: Schema.optional(Schema.Boolean),
                        shortcut: Schema.optional(Schema.String),
                        tone: Schema.optional(Tone),
                    }),
                ),
                ariaLabel: Schema.optional(Schema.String),
                disabled: Schema.optional(Schema.Boolean),
                side: MenuProps.fields.side,
                align: MenuProps.fields.align,
                sideOffset: MenuProps.fields.sideOffset,
            }),
            model: Model,
            message: Message,
            events: Events,
            slots: ['trigger'],
        }).make({
            init: () => ({ open: false }),
            update: {
                RequestedOpen: ($) => $.evolve({ open: $.props.disabled !== true }),
                RequestedClose: ($) => $.evolve({ open: false }),
                PickedItem: ($, { value }) => $.set({ open: false }).emit(Events.Picked({ value })),
            },
            view: (h, model) => {
                const { props } = h;
                const entries = props.items.map(({ label, disabled, shortcut, tone }, position) => ({ value: `${position}`, label, disabled, shortcut, tone }));
                return Menu(h, {
                    props: { open: model.open, items: entries, disabled: props.disabled === true || props.items.every(({ disabled }) => disabled === true), side: props.side, align: props.align, sideOffset: props.sideOffset },
                    onEmit: {
                        RequestedOpen: () => Message.RequestedOpen(),
                        RequestedClose: () => Message.RequestedClose(),
                        Picked: ({ value }) =>
                            pipe(
                                decodePosition(value),
                                Option.flatMap((position) => Array.get(props.items, position)),
                                Option.map((picked) => Message.PickedItem({ value: picked.value })),
                                Option.getOrUndefined,
                            ),
                        Highlighted: () => undefined,
                        RequestedQuery: () => undefined,
                        Settled: () => undefined,
                    },
                    view: (menu) =>
                        h.div
                            .attr('data-overlay-anchor', '')
                            .children(
                                menu.trigger({ element: h.button.attr('aria-label', props.ariaLabel) }).children(props.label ?? h.slots.trigger),
                                menu.mounted
                                    ? menu
                                          .positioner(h.div)
                                          .children(
                                              menu
                                                  .popup(h.div.attr('data-surface', 'elevated'))
                                                  .children(
                                                      entries.map((entry) =>
                                                          menu
                                                              .item({ element: h.div.key(entry.value).attr('data-tone', entry.tone === 'danger' ? 'danger' : undefined), value: entry.value })
                                                              .children(h.span.attr('data-menu-label', '').children(entry.label), entry.shortcut === undefined ? undefined : h.kbd.children(entry.shortcut)),
                                                      ),
                                                  ),
                                          )
                                    : undefined,
                            ),
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionMenu };
