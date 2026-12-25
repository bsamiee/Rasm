import { FocusScope } from '@rasm/web-interaction/focus/scope';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Shown: { open: Schema.Boolean }, Edited: { editing: Schema.Boolean } });

const PanelMessage = UiSchema.TaggedEnum({ Layers: { open: Schema.Boolean }, Styles: { open: Schema.Boolean }, Moved: {}, Merged: {} });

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
                                editing
                                    ? h.div
                                          .attrs({ role: 'group', 'aria-label': 'Title' })
                                          .onMount(FocusScope({ initial: 'input' }))
                                          .children(h.input.attr('aria-label', 'Title text'), h.button.on('click', Message.Edited({ editing: false })).children('Done'))
                                    : undefined,
                                h.button
                                    .attr('inert', editing ? '' : undefined)
                                    .on('click', Message.Edited({ editing: true }))
                                    .children('Edit title'),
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
    update: { Layers: ($, { open }) => $.evolve({ layers: open }), Styles: ($, { open }) => $.evolve({ styles: open }), Moved: ($) => $.evolve({ layers: false, styles: true }), Merged: ($) => $.evolve({ merged: true }) },
    view: (h, { layers, styles, merged }) =>
        h.div.children(
            h.button.on('click', PanelMessage.Layers({ open: true })).children('Layers'),
            h.input
                .attr('aria-label', 'Filter')
                .on('input', PanelMessage.Layers({ open: false }))
                .on('keydown', ({ key }) => (key === 'ArrowDown' ? PanelMessage.Layers({ open: true }) : undefined)),
            layers
                ? h.div
                      .key('layers')
                      .attrs({ role: 'group', 'aria-label': 'Layers' })
                      .onMount(FocusScope({ contain: h.props.contain, initial: 'button' }))
                      .children(
                          h.button.on('click', PanelMessage.Styles({ open: true })).children('Layer styles'),
                          h.div.attr('hidden', merged && h.props.contain ? 'until-found' : undefined).children(
                              h.button
                                  .attr('disabled', merged && !h.props.contain ? '' : undefined)
                                  .on('click', PanelMessage.Merged())
                                  .children('Merge layers'),
                          ),
                          h.button.on('click', PanelMessage.Moved()).children('On to styles'),
                          h.button.on('click', PanelMessage.Layers({ open: false })).children('Hide layers'),
                      )
                : undefined,
            styles
                ? h.div
                      .key('styles')
                      .attrs({ role: 'group', 'aria-label': 'Styles' })
                      .onMount(FocusScope({ contain: false, initial: 'input' }))
                      .children(h.button.on('click', PanelMessage.Layers({ open: false })).children('Close layers'), h.input.attr('aria-label', 'Style name'), h.button.on('click', PanelMessage.Styles({ open: false })).children('Close styles'))
                : undefined,
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusScopeCases = { ...Case.make(TitleEditor, { nested: {} } as const), ...Case.make(DockPanels, { side: { props: { contain: false } }, held: { props: { contain: true } } } as const) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusScopeCases };
