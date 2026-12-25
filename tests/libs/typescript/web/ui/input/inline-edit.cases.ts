import { InputField } from '@rasm/web-ui/input/field';
import { InlineEdit } from '@rasm/web-ui/input/inline-edit';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Input } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Renamed: { title: Schema.String }, Answered: { refused: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const TitleEdit = InlineEdit.of(Schema.NonEmptyString, (h, field) => InputField(h, { ...field, labelElement: 'label', filled: field.value !== null }, (control) => Input(h, { element: control.control(h.input), props: { value: field.value ?? '' }, onUpdate: ({ value }) => field.onUpdate?.(value) })));

const Sheet = Html.component({ name: 'Sheet', model: Schema.Struct({ title: Schema.String, requested: Schema.NullOr(Schema.String), refused: Schema.Boolean }), message: Message }).make({
    init: () => ({ title: 'Plan', requested: null, refused: false }),
    update: { Renamed: ($, { title }) => $.evolve({ requested: title, refused: false }), Answered: ($, { refused }) => $.set({ title: refused ? $.model.title : ($.model.requested ?? $.model.title), requested: null, refused }) },
    view: (h, { title, requested, refused }) =>
        h.main(
            TitleEdit(h, { label: 'Title', value: title, text: title, busy: requested !== null, error: refused ? 'This name is taken' : undefined, onCommit: ({ value }) => Message.Renamed({ title: value }) }),
            Button(h, { onPress: Message.Answered({ refused: false }) }).children('Accept'),
            Button(h, { onPress: Message.Answered({ refused: true }) }).children('Refuse'),
            h.output.attr('aria-label', 'Requested').children(requested ?? ''),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const InlineEditCases = Case.make(Sheet, { title: { props: {} } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InlineEditCases };
