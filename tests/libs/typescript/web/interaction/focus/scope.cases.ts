import { FocusScope } from '@rasm/web-interaction/focus/scope';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Shown: { open: Schema.Boolean }, Edited: { editing: Schema.Boolean } });

const PanelMessage = UiSchema.TaggedEnum({ Layers: { open: Schema.Boolean }, Styles: { open: Schema.Boolean }, Merged: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const TitleEditor = Html.component({ name: 'TitleEditor', model: Schema.Struct({ open: Schema.Boolean, editing: Schema.Boolean }), message: Message }).make({
    init: () => ({ open: false, editing: false }),
    update: { Shown: ($, { open }) => $.evolve({ open }), Edited: ($, { editing }) => $.evolve({ editing }) },
    view: (h, { open, editing }) =>
        Dialog(h, {
            props: { open },
            onEmit: { RequestedOpen: () => Message.Shown({ open: true }), RequestedClose: () => Message.Shown({ open: false }), Settled: () => undefined },
            view: (dialog) =>
                h.div.children(
                    dialog.trigger(h.button).children('Sheet settings'),
                    dialog.portal(h.div)?.children(
                        dialog.viewport(h.div).children(
                            dialog.popup(h.div).children(
                                dialog.title(h.h2).children('Sheet settings'),
                                h.button.on('click', Message.Edited({ editing: true })).children('Edit title'),
                                editing
                                    ? h.div
                                          .attrs({ role: 'group', 'aria-label': 'Title', tabindex: '-1' })
                                          .onMount(FocusScope({ initial: 'input' }))
                                          .children(h.input.attr('aria-label', 'Title text'), h.button.on('click', Message.Edited({ editing: false })).children('Done'))
                                    : undefined,
                                dialog.close(h.button).children('Close'),
                            ),
                        ),
                    ),
                    h.output.attr('aria-label', 'Reports').children(editing ? 'editing' : 'reading'),
                ),
        }),
});

const DockPanels = Html.component({ name: 'DockPanels', props: Schema.Struct({ contain: Schema.Boolean }), model: Schema.Struct({ layers: Schema.Boolean, styles: Schema.Boolean, merged: Schema.Boolean }), message: PanelMessage }).make({
    init: () => ({ layers: false, styles: false, merged: false }),
    update: { Layers: ($, { open }) => $.evolve({ layers: open }), Styles: ($, { open }) => $.evolve({ styles: open }), Merged: ($) => $.evolve({ merged: true }) },
    view: (h, { layers, styles, merged }) =>
        h.div.children(
            h.button.on('click', PanelMessage.Layers({ open: true })).children('Layers'),
            layers
                ? h.div
                      .attrs({ role: 'group', 'aria-label': 'Layers', tabindex: '-1' })
                      .onMount(FocusScope({ contain: h.props.contain }))
                      .children(
                          h.button.on('click', PanelMessage.Styles({ open: true })).children('Layer styles'),
                          h.button
                              .attr('disabled', merged ? '' : undefined)
                              .on('click', PanelMessage.Merged())
                              .children('Merge layers'),
                      )
                : undefined,
            h.input.attr('aria-label', 'Filter').on('input', PanelMessage.Layers({ open: false })),
            styles
                ? h.div
                      .attrs({ role: 'group', 'aria-label': 'Styles', tabindex: '-1' })
                      .onMount(FocusScope({ contain: false }))
                      .children(h.button.on('click', PanelMessage.Layers({ open: false })).children('Close layers'), h.button.on('click', PanelMessage.Styles({ open: false })).children('Close styles'))
                : undefined,
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusScopeCases = { ...Case.make(TitleEditor, { nested: {} } as const), ...Case.make(DockPanels, { side: { props: { contain: false } }, held: { props: { contain: true } } } as const) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusScopeCases };
