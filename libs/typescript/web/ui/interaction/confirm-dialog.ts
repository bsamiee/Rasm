import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { AlertDialog } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const ConfirmDialogMessage = UiSchema.TaggedEnum({ RequestedOpen: {}, RequestedClose: {}, ClickedConfirm: {} });
const ConfirmDialogEvents = UiSchema.TaggedEnum({ Confirmed: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ConfirmDialog = Html.component({
    name: 'ConfirmDialog',
    props: Schema.Struct({ triggerLabel: Schema.String, title: Schema.String, description: Schema.String, confirmLabel: Schema.String, cancelLabel: Schema.String, disabled: Schema.optional(Schema.Boolean) }),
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
            props: { open: model.open, forceRenderBackdrop: true },
            onEmit: { RequestedOpen: () => ConfirmDialogMessage.RequestedOpen(), RequestedClose: () => ConfirmDialogMessage.RequestedClose(), Settled: () => undefined },
            view: (dialog) => {
                const trigger = dialog.trigger(h.button.attrs({ 'data-confirm-dialog-trigger': '', disabled: props.disabled === true ? '' : undefined })).children(props.triggerLabel);
                const actions = h.div
                    .attr('data-confirm-dialog-actions', '')
                    .children(dialog.initialFocus(dialog.close(h.button.attr('data-confirm-dialog-cancel', ''))).children(props.cancelLabel), h.button.attrs({ 'data-confirm-dialog-confirm': '', type: 'button' }).on('click', ConfirmDialogMessage.ClickedConfirm()).children(props.confirmLabel));
                const popup = dialog.popup(h.div.attr('data-confirm-dialog-popup', '')).children(dialog.title(h.h2).children(props.title), dialog.description(h.p).children(props.description), actions);
                const portal = dialog.portal(h.div)?.children(dialog.backdrop(h.div.attr('data-confirm-dialog-backdrop', '')), dialog.viewport(h.div.attr('data-confirm-dialog-viewport', '')).children(popup));
                return h.div.attr('data-confirm-dialog', '').children(trigger, portal);
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ConfirmDialog };
