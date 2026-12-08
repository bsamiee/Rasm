import { Array, Schema, String } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Input, Field as KitField } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const FieldEvents = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Left: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Field = Html.component({
    name: 'Field',
    props: Schema.Struct({
        label: Schema.String,
        description: Schema.optional(Schema.String),
        placeholder: Schema.optional(Schema.String),
        name: Schema.optional(Schema.String),
        type: Schema.optional(Schema.Literals(['text', 'email', 'url', 'tel', 'search', 'password', 'textarea'])),
        required: Schema.optional(Schema.Boolean),
        disabled: Schema.optional(Schema.Boolean),
        value: Schema.String,
        errors: Schema.String.pipe(Schema.Array, Schema.optional),
    }),
    model: Schema.Null,
    message: FieldEvents,
    events: FieldEvents,
}).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => {
        const { label, description, placeholder, name, type = 'text', required, disabled, value, errors = [] } = h.props;
        return KitField(h, {
            props: { disabled, invalid: Array.isReadonlyArrayNonEmpty(errors) || undefined, described: description !== undefined, filled: String.isNonEmpty(value) },
            view: (field) => {
                const attributes = { 'data-field-control': '', name, placeholder, required: required === true ? '' : undefined };
                return field.root(h.div.attr('data-field', '')).children(
                    field.label(h.label.attr('data-field-label', '')).children(label),
                    description === undefined ? undefined : field.description(h.p.attr('data-field-description', '')).children(description),
                    field.error(h.div.attr('data-field-error', ''))?.children(errors.map((error) => h.p.key(error).children(error))),
                    type === 'textarea'
                        ? field
                              .control(h.textarea)
                              .attrs(attributes)
                              .value(value)
                              .on('input', ({ value: edited }) => FieldEvents.Edited({ value: edited }))
                              .on('blur', FieldEvents.Left())
                        : Input(h, { element: field.control(h.input).attrs({ ...attributes, type }), props: { value, disabled: field.disabled }, onUpdate: ({ value: edited }) => FieldEvents.Edited({ value: edited }) }).on('blur', FieldEvents.Left()),
                );
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Field };
