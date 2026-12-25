import { FocusFirst } from '@rasm/web-interaction/focus/first';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const Form = Html.ref('Form', 'form');

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Exported: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const ExportForm = Html.component({ name: 'ExportForm', props: Schema.Struct({ refused: Schema.optional(Schema.String) }), model: Schema.Struct({ tried: Schema.Boolean }), message: Message }).make({
    init: () => ({ tried: false }),
    update: { Exported: ($) => $.evolve({ tried: true }).run(FocusFirst.make({ ref: Form })) },
    view: (h, { tried }) => {
        const field = (name: string) => h.label.children(name, h.input.attrs({ name, 'aria-invalid': tried && name === h.props.refused ? 'true' : undefined }));
        return h.div.children(
            h.form.ref(Form).children(field('Title'), h.details.children(h.summary.children('Paper'), field('Scale')), h.section.attrs({ hidden: 'until-found', 'aria-label': 'Margins' }).children(h.details.children(h.summary.children('Edges'), field('Left margin')))),
            h.button.on('click', Message.Exported()).children('Export'),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FocusFirstCases = Case.make(ExportForm, { accepted: { props: {} }, scale: { props: { refused: 'Scale' } }, margin: { props: { refused: 'Left margin' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusFirstCases };
