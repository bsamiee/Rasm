import { Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, DialogDismissReason, DialogProps, Dialog } from 'effect/ui/kit';
import { LocaleProvider } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

const Presentation = Schema.Literals(['modal', 'sheet', 'fullscreen', 'command']);

const Surface = Schema.Literals(['elevated', 'glass']);

const Events = UiSchema.TaggedEnum({ RequestedClose: { reason: DialogDismissReason }, Settled: { open: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const OverlayDialog = Object.assign(
    Html.component({
        name: 'OverlayDialog',
        props: Schema.Struct({ ...DialogProps.fields, title: Schema.String, description: Schema.optional(Schema.String), refusal: Schema.optional(Schema.String), presentation: Schema.optional(Presentation), surface: Schema.optional(Surface) }),
        model: Schema.Null,
        message: Events,
        events: Events,
        slots: ['body'],
        reads: { locale: { provider: LocaleProvider, optional: true } },
    }).make({
        init: () => null,
        update: ($, event) => $.emit(event),
        view: (h) => {
            const { title, description, refusal, presentation = 'modal', surface = 'elevated' } = h.props;
            const status = h.id('refusal');
            const closeLabel = LocaleProvider.text(h.reads.locale).close;
            return Dialog(h, {
                props: Struct.pick(h.props, Struct.keys(DialogProps.fields)),
                onEmit: { RequestedClose: (event) => (refusal === undefined ? event : undefined), RequestedOpen: () => undefined, Settled: (event) => event },
                view: (dialog) =>
                    h.div.children(
                        dialog
                            .portal(h.div)
                            ?.children(
                                dialog.backdrop(h.div.attrs({ 'data-overlay-backdrop': '', 'data-presence': '' })),
                                dialog
                                    .viewport(h.div.attrs({ 'data-overlay-viewport': '', 'data-overlay-presentation': presentation }))
                                    .children(
                                        dialog
                                            .popup(h.div.attrs({ 'data-overlay-popup': '', 'data-overlay-presentation': presentation, 'data-presence': '', 'data-surface': surface }))
                                            .children(
                                                dialog.title(h.h2.attr('data-overlay-title', '')).children(title),
                                                description === undefined ? undefined : dialog.description(h.p.attr('data-overlay-description', '')).children(description),
                                                h.slots.body,
                                                h.div
                                                    .attr('data-overlay-dismiss', '')
                                                    .children(
                                                        refusal === undefined ? undefined : h.output.attrs({ id: status, 'data-overlay-refusal': '' }).children(refusal),
                                                        (refusal === undefined
                                                            ? Button(h, { element: dialog.close(h.button.attr('data-overlay-close', '')) })
                                                            : Button(h, { element: h.button.attrs({ 'data-overlay-close': '', 'aria-describedby': status }), props: { disabled: true, focusableWhenDisabled: true } })
                                                        ).children(closeLabel),
                                                    ),
                                            ),
                                    ),
                            ),
                    ),
            });
        },
    }),
    { Presentation, Surface },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { OverlayDialog };
