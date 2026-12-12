import { Array, Option, Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Field } from 'effect/ui/kit';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Choice = {
    of: <A, I>(value: Schema.Codec<A, I>) => {
        const equivalent = Schema.toEquivalence(value);
        const ChoiceEvents = UiSchema.TaggedEnum({ Changed: { value } });
        return Html.component({
            name: 'Choice',
            props: Schema.Struct({
                label: Schema.String,
                description: Schema.optional(Schema.String),
                required: Schema.optional(Schema.Boolean),
                disabled: Schema.optional(Schema.Boolean),
                control: Schema.optional(Schema.Literals(['radios', 'select'])),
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
                const { label, description, required, disabled, control = 'radios', options, value: chosen, errors = [] } = h.props;
                const name = h.id('options');
                const keyed = options.map((option, index) => ({ ...option, key: `${index}` }));
                const byKey = Record.fromIterableWith(keyed, (option) => [option.key, option.value]);
                const picked = Option.fromNullOr(chosen).pipe(
                    Option.flatMap((current) => Array.findFirst(keyed, (option) => equivalent(option.value, current))),
                    Option.map(({ key }) => key),
                );
                const changed = (key: string) =>
                    Record.get(byKey, key).pipe(
                        Option.map((next) => ChoiceEvents.Changed({ value: next })),
                        Option.getOrUndefined,
                    );
                return Field(h, {
                    props: { disabled, invalid: Array.isReadonlyArrayNonEmpty(errors) || undefined, described: description !== undefined, filled: chosen !== null },
                    view: (field) => {
                        const notes = [description === undefined ? undefined : field.description(h.p.attr('data-field-description', '')).children(description), field.error(h.div.attr('data-field-error', ''))?.children(errors.map((error) => h.p.key(error).children(error)))];
                        return control === 'select'
                            ? field.root(h.div.attr('data-field', '')).children(
                                  field.label(h.label.attr('data-field-label', '')).children(label),
                                  notes,
                                  field
                                      .control(h.select.attr('data-field-control', ''))
                                      .attr('required', required === true ? '' : undefined)
                                      .value(Option.getOrElse(picked, () => ''))
                                      .on('change', ({ value: key }) => changed(key))
                                      .children(
                                          Option.isNone(picked) ? h.option.key('unpicked').attrs({ value: '', disabled: '', hidden: '' }) : undefined,
                                          keyed.map((option) =>
                                              h.option
                                                  .key(option.key)
                                                  .attrs({ value: option.key, disabled: option.disabled === true ? '' : undefined })
                                                  .children(option.label),
                                          ),
                                      ),
                              )
                            : field.root(field.group(h.fieldset.attr('data-field', ''))).children(
                                  field.legend(h.legend.attr('data-field-label', '')).children(label),
                                  notes,
                                  h.div.attr('data-choice', '').children(
                                      keyed.map((option) =>
                                          h.label
                                              .key(option.key)
                                              .attr('data-choice-option', '')
                                              .children(
                                                  field
                                                      .member(h.input)
                                                      .attrs({ type: 'radio', name, value: option.key, required: required === true ? '' : undefined })
                                                      .disabled(option.disabled === true)
                                                      .checked(Option.contains(picked, option.key))
                                                      .on('change', ({ value: key }) => changed(key)),
                                                  option.label,
                                              ),
                                      ),
                                  ),
                              );
                    },
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Choice };
