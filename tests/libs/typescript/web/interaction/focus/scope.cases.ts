import { FocusScope } from '@rasm/web-interaction/focus/scope';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Shown: { open: Schema.Boolean }, Edited: { editing: Schema.Boolean } });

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusScopeCases = Case.make(TitleEditor, { nested: {} } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusScopeCases };
