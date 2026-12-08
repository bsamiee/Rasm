import { Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { DialogDismissReason, DialogProps, Dialog as KitDialog } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

// --- [MODELS] --------------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ RequestedClose: { reason: DialogDismissReason }, Settled: { open: Schema.Boolean } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Dialog = Html.component({
    name: 'OverlayDialog',
    props: Schema.Struct({ ...DialogProps.fields, title: Schema.String, description: Schema.optionalKey(Schema.String) }),
    model: Schema.Null,
    message: Events,
    events: Events,
    slots: ['body'],
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) => {
        const { title, description } = h.props;
        return KitDialog(h, {
            props: Struct.pick(h.props, Struct.keys(DialogProps.fields)),
            onEmit: {
                RequestedClose: ({ reason }) => Events.RequestedClose({ reason }),
                RequestedOpen: () => undefined,
                Settled: ({ open }) => Events.Settled({ open }),
            },
            view: (dialog) =>
                h.div.children(
                    dialog
                        .portal(h.div)
                        ?.children(
                            dialog.backdrop(h.div.attr('data-overlay-backdrop', '')),
                            dialog
                                .viewport(h.div.attr('data-overlay-viewport', ''))
                                .children(
                                    dialog
                                        .popup(h.div.attr('data-overlay-popup', ''))
                                        .children(dialog.title(h.h2).children(title), description === undefined ? undefined : dialog.description(h.p).children(description), h.slots.body, dialog.close(h.button.attr('data-overlay-close', '')).children(Messages.builtin(h.reads.locale ?? undetermined).close)),
                                ),
                        ),
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialog };
