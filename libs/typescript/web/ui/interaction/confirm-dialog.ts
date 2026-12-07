import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { AlertDialog } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const ConfirmDialogProps = Schema.Struct({
    triggerLabel: Schema.String,
    title: Schema.String,
    description: Schema.String,
    confirmLabel: Schema.String,
    cancelLabel: Schema.String,
    disabled: Schema.optional(Schema.Boolean),
    triggerClass: Schema.optional(Schema.String),
    backdropClass: Schema.optional(Schema.String),
    viewportClass: Schema.optional(Schema.String),
    popupClass: Schema.optional(Schema.String),
    actionsClass: Schema.optional(Schema.String),
    confirmClass: Schema.optional(Schema.String),
    cancelClass: Schema.optional(Schema.String),
});

const ConfirmDialogMessage = UiSchema.TaggedEnum({
    RequestedOpen: {},
    RequestedClose: {},
    ClickedConfirm: {},
});

const ConfirmDialogEvents = UiSchema.TaggedEnum({
    Confirmed: {},
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ConfirmDialog = Html.component({
    name: 'ConfirmDialog',
    props: ConfirmDialogProps,
    model: Schema.Struct({ open: Schema.Boolean }),
    message: ConfirmDialogMessage,
    events: ConfirmDialogEvents,
}).make({
    init: () => ({ open: false }),
    update: {
        RequestedOpen: ($) => ($.props.disabled === true ? $.model : $.evolve({ open: true })),
        RequestedClose: ($) => $.evolve({ open: false }),
        ClickedConfirm: ($) => $.set({ open: false }).emit(ConfirmDialogEvents.Confirmed()),
    },
    view: (h, model) => {
        const { props } = h;
        return AlertDialog(h, {
            props: { open: model.open },
            onEmit: {
                RequestedOpen: () => ConfirmDialogMessage.RequestedOpen(),
                RequestedClose: () => ConfirmDialogMessage.RequestedClose(),
                Settled: () => undefined,
            },
            view: (dialog) =>
                h.div(
                    dialog.trigger(h.button.class(props.triggerClass).attr('disabled', props.disabled === true ? '' : undefined)).children(props.triggerLabel),
                    dialog
                        .portal(h.div)
                        ?.children(
                            dialog.backdrop(h.div.class(props.backdropClass)),
                            dialog
                                .viewport(h.div.class(props.viewportClass))
                                .children(
                                    dialog
                                        .popup(h.div.class(props.popupClass))
                                        .children(
                                            dialog.title(h.h2).children(props.title),
                                            dialog.description(h.p).children(props.description),
                                            h.div
                                                .class(props.actionsClass)
                                                .children(dialog.initialFocus(dialog.close(h.button.class(props.cancelClass))).children(props.cancelLabel), h.button.class(props.confirmClass).attr('type', 'button').on('click', ConfirmDialogMessage.ClickedConfirm()).children(props.confirmLabel)),
                                        ),
                                ),
                        ),
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfirmDialog, ConfirmDialogEvents, ConfirmDialogProps };
