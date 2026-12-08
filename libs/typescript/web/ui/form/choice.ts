import { Array, Option, Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Field, RadioGroup } from 'effect/ui/kit';

// --- [OPERATIONS] ----------------------------------------------------------------------

const of = <A, I>(value: Schema.Codec<A, I>) => {
    const equivalent = Schema.toEquivalence(value);
    const ChoiceEvents = UiSchema.TaggedEnum({ Changed: { value } });
    return Html.component({
        name: 'Choice',
        props: Schema.Struct({
            label: Schema.String,
            description: Schema.optional(Schema.String),
            required: Schema.optional(Schema.Boolean),
            disabled: Schema.optional(Schema.Boolean),
            options: Schema.NonEmptyArray(Schema.Struct({ value, label: Schema.String, disabled: Schema.optional(Schema.Boolean) })),
            value: Schema.NullOr(value),
            errors: Schema.String.pipe(Schema.Array, Schema.optional),
        }),
        model: Schema.Null,
        message: ChoiceEvents,
        events: ChoiceEvents,
    }).make({
        init: () => null,
        update: ($, message) => $.emit(message),
        view: (h) => {
            const { label, description, required, disabled, options, value: chosen, errors = [] } = h.props;
            const keyed = options.map((option, index) => ({ ...option, key: `${index}` }));
            const byKey = Record.fromIterableWith(keyed, (option) => [option.key, option.value]);
            return Field(h, {
                props: { disabled, invalid: Array.isReadonlyArrayNonEmpty(errors) || undefined, described: description !== undefined, filled: chosen !== null },
                view: (field) =>
                    RadioGroup(h, {
                        props: {
                            value: Option.fromNullOr(chosen).pipe(
                                Option.flatMap((current) => Array.findFirst(keyed, (option) => equivalent(option.value, current))),
                                Option.map(({ key }) => key),
                                Option.getOrNull,
                            ),
                            items: keyed.map((option) => ({ value: option.key, disabled: option.disabled })),
                            disabled: field.disabled,
                            required,
                            invalid: field.invalid,
                        },
                        onEmit: {
                            Picked: ({ value: picked }) =>
                                Record.get(byKey, picked).pipe(
                                    Option.map((next) => ChoiceEvents.Changed({ value: next })),
                                    Option.getOrUndefined,
                                ),
                        },
                        view: (group) =>
                            field
                                .root(h.div.attr('data-field', ''))
                                .children(
                                    field.legend(h.span.attr('data-field-label', '')).children(label),
                                    description === undefined ? undefined : field.description(h.p.attr('data-field-description', '')).children(description),
                                    field.error(h.div.attr('data-field-error', ''))?.children(errors.map((error) => h.p.key(error).children(error))),
                                    group.root(field.group(h.div.attr('data-choice', ''))).children(keyed.map((option) => group.radio({ element: field.member(h.button.attr('data-choice-option', '')).key(option.key), value: option.key }).children(option.label))),
                                ),
                    }),
            });
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Choice = { of } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Choice };
