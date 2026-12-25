import { FormField } from '@rasm/web-ui/form/field';
import { Schema } from 'effect';
import { Component } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';

// --- [OPERATIONS] ----------------------------------------------------------------------

const NotesRef = Html.ref('FieldNotes', 'textarea');

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusedNotes = Object.assign(
    Html.component({ name: 'FocusedNotes', model: Schema.Null, message: Schema.Never }).make({
        init: ($) => $.set(null).run(HtmlCommand.focus(NotesRef, () => Component.noop)),
        update: ($) => $.model,
        view: (h) => FormField.Parts(h, { props: { label: 'Notes' }, view: (field) => field.root(h.div).children(field.label(h.label), field.control(h.textarea).ref(NotesRef)) }),
    }),
    { NotesRef },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusedNotes };
